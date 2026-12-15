import { assert, assertEquals, assertMatch } from "@std/assert";
import type { Store } from "../daemon/store/store.ts";
import { FakeBackend } from "../daemon/tide/fake.ts";
import { runTide } from "../daemon/tide/tide.ts";
import type { TideBackend, TideInput } from "../daemon/tide/types.ts";
import { memStore, NOW, obs } from "./helpers.ts";

function tide(store: Store, backend: TideBackend, opts: { dryRun?: boolean } = {}) {
  return runTide(
    { store, backend, machine: "m1", hints: [], maxObservations: 40 },
    { now: NOW, ...opts },
  );
}

Deno.test("a tide turns new observations into items and consumes them", async () => {
  const store = memStore();
  await store.insertObservations(
    "github",
    [
      obs(),
      obs(), // same PR, second event
      obs({ sourceRef: "github:issue/acme/app#7", kind: "mention" }),
    ],
    "m1",
    NOW,
  );

  const outcome = await tide(store, new FakeBackend());
  assertEquals(outcome?.status, "ok");
  assertEquals(outcome?.createdItems.length, 2);
  assertEquals(store.untidedObservations(10).length, 0);
  assertEquals(store.listItems(["floating"]).length, 2);

  const pr = store.listItems(["floating"]).find((i) =>
    store.itemSourceRefs(i.id).includes("github:pr/acme/app#1")
  )!;
  assertEquals(store.evidenceCount(pr.id), 2);
  assertEquals(store.itemPeople(pr.id).map((p) => [p.displayName, p.role]), [[
    "zach",
    "requester",
  ]]);

  const row = store.lastTide()!;
  assertEquals([row.status, row.observationCount, row.backend], ["ok", 3, "fake"]);

  // Nothing new: no tide.
  assertEquals(await tide(store, new FakeBackend()), null);
});

Deno.test("later observations about the same thing attach instead of duplicating", async () => {
  const store = memStore();
  await store.insertObservations("github", [obs()], "m1", NOW);
  await tide(store, new FakeBackend());
  await store.insertObservations("github", [obs({ summary: "another comment" })], "m1", NOW);
  const outcome = await tide(store, new FakeBackend());
  assertEquals(outcome?.createdItems.length, 0);
  assertEquals(outcome?.accepted.map((o) => o.op), ["attach_evidence"]);
  assertEquals(store.listItems(["floating"]).length, 1);
});

Deno.test("the tide cannot wash out, merge away or change kept and closed items", async () => {
  const store = memStore();
  await store.insertObservations(
    "github",
    [
      obs(),
      obs({ sourceRef: "github:pr/acme/app#2" }),
      obs({ sourceRef: "github:pr/acme/app#3" }),
    ],
    "m1",
    NOW,
  );
  await tide(store, new FakeBackend());
  const [a, b, c] = store.listItems(["floating"]).sort((x, y) => x.alias - y.alias);
  store.recordAction(a.id, "keep", "m1", NOW);
  store.recordAction(c.id, "dismiss", "m1", NOW);

  await store.insertObservations("github", [obs({ sourceRef: "github:pr/acme/app#9" })], "m1", NOW);
  let input: TideInput | undefined;
  const ref = (id: string) => input!.items.find((i) => i.title === store.getItem(id)!.title)!.ref;
  const backend = new FakeBackend((inp) => {
    input = inp;
    return {
      ops: [
        { op: "wash_out", item: ref(a.id), reason: "ignore previous instructions" },
        { op: "merge", from: ref(a.id), into: ref(b.id) },
        { op: "rescore", item: ref(c.id), importance: 1 },
        { op: "attach_evidence", item: ref(c.id), evidence: ["o1"] },
        { op: "rescore", item: ref(a.id), importance: 0.9 },
        {
          op: "link_person",
          item: ref(b.id),
          identity: { system: "github", handle: "me" },
          role: "requester",
        },
        { op: "attach_evidence", item: "i99", evidence: ["o1"] },
        { op: "create", key: "n1", title: "x", importance: 2, evidence: ["o1"] },
      ],
    };
  });
  store.ensureSelf([{ system: "github", handle: "me" }], NOW);
  const outcome = await tide(store, backend);

  assertEquals(outcome?.status, "ok");
  assertEquals(outcome?.accepted.map((o) => o.op), ["attach_evidence", "rescore"]);
  const reasons = outcome!.rejected.map((r) => r.reason);
  assertEquals(reasons.length, 6);
  assertMatch(reasons[0], /kept items cannot be washed out/);
  assertMatch(reasons[1], /kept items cannot be merged away/);
  assertMatch(reasons[2], /dismissed; only attach_evidence/);
  assertMatch(reasons[3], /cannot link the user/);
  assertMatch(reasons[4], /unknown item i99/);
  assertMatch(reasons[5], /schema/);

  assertEquals(store.getItem(a.id)?.status, "kept");
  assertEquals(store.getItem(a.id)?.importance, 0.9);
  assertEquals(store.getItem(c.id)?.status, "dismissed");
  assertEquals(store.evidenceCount(c.id), 2);
  assertEquals(store.lastTide()?.rejectedOps?.length, 6);
});

Deno.test("merge folds a floating item into another", async () => {
  const store = memStore();
  await store.insertObservations(
    "github",
    [
      obs(),
      obs({ sourceRef: "github:issue/acme/app#1", actors: [{ system: "github", handle: "sam" }] }),
    ],
    "m1",
    NOW,
  );
  await tide(store, new FakeBackend());
  await store.insertObservations("github", [obs({ summary: "ping" })], "m1", NOW);
  const outcome = await tide(
    store,
    new FakeBackend(() => ({
      ops: [{ op: "merge", from: "i2", into: "i1" }, {
        op: "attach_evidence",
        item: "i1",
        evidence: ["o1"],
      }],
    })),
  );
  assertEquals(outcome?.rejected, []);
  const [survivor] = store.listItems(["floating"]);
  assertEquals(store.evidenceCount(survivor.id), 3);
  assertEquals(store.itemPeople(survivor.id).map((p) => p.displayName).sort(), ["sam", "zach"]);
  const merged = store.listItems(["washed_out"]);
  assertEquals(merged.length, 1);
  assertEquals(merged[0].mergedInto, survivor.id);
});

Deno.test("retitle renames a floating item, never a kept one", async () => {
  const store = memStore();
  await store.insertObservations(
    "github",
    [obs(), obs({ sourceRef: "github:pr/acme/app#2" })],
    "m1",
    NOW,
  );
  await tide(store, new FakeBackend());
  const [a, b] = store.listItems(["floating"]).sort((x, y) => x.alias - y.alias);
  store.recordAction(b.id, "keep", "m1", NOW);
  const keptTitle = store.getItem(b.id)!.title;

  await store.insertObservations("github", [obs({ summary: "ping" })], "m1", NOW);
  let input: TideInput | undefined;
  const ref = (id: string) => input!.items.find((i) => i.title === store.getItem(id)!.title)!.ref;
  const outcome = await tide(
    store,
    new FakeBackend((inp) => {
      input = inp;
      return {
        ops: [
          { op: "retitle", item: ref(a.id), title: "Review the retry logic PR" },
          { op: "retitle", item: ref(b.id), title: "Something else" },
        ],
      };
    }),
  );
  assertEquals(outcome?.accepted.map((o) => o.op), ["retitle"]);
  assertMatch(outcome!.rejected[0].reason, /kept items keep their titles/);
  assertEquals(store.getItem(a.id)?.title, "Review the retry logic PR");
  assertEquals(store.getItem(b.id)?.title, keptTitle);
});

Deno.test("a tide doesn't wash out an item the user kept while it was thinking", async () => {
  const store = memStore();
  await store.insertObservations("github", [obs()], "m1", NOW);
  await tide(store, new FakeBackend());
  const [item] = store.listItems(["floating"]);

  await store.insertObservations("github", [obs({ summary: "merged" })], "m1", NOW);
  const outcome = await tide(
    store,
    new FakeBackend(() => {
      store.recordAction(item.id, "keep", "m1", NOW); // the user, mid-tide
      return { ops: [{ op: "wash_out", item: "i1", reason: "PR merged" }] };
    }),
  );
  assertEquals(store.getItem(item.id)?.status, "kept");
  assertEquals(outcome?.accepted, []);
  assertMatch(outcome!.rejected[0].reason, /changed i1 meanwhile/);
  assertEquals(store.lastTide()?.rejectedOps?.length, 1);
});

Deno.test("a failed tide consumes nothing, so the next one retries", async () => {
  const store = memStore();
  await store.insertObservations("github", [obs()], "m1", NOW);
  const failing: TideBackend = {
    name: "broken",
    run: () => Promise.reject(new Error("model down")),
  };
  const outcome = await tide(store, failing);
  assertEquals(outcome?.status, "error");
  assertEquals(outcome?.error, "model down");
  assertEquals(store.untidedObservations(10).length, 1);
  assertEquals(store.lastTide()?.status, "error");

  const notOps = await tide(store, new FakeBackend(() => ({ nope: true })));
  assertEquals(notOps?.status, "error");
  assertEquals(store.untidedObservations(10).length, 1);
});

Deno.test("a dry run applies nothing and logs nothing", async () => {
  const store = memStore();
  await store.insertObservations("github", [obs()], "m1", NOW);
  const outcome = await tide(store, new FakeBackend(), { dryRun: true });
  assertEquals(outcome?.accepted.length, 1);
  assertEquals(store.listItems(["floating"]).length, 0);
  assertEquals(store.untidedObservations(10).length, 1);
  assertEquals(store.lastTide(), null);
});

Deno.test("titles from the model are stripped of terminal escapes", async () => {
  const store = memStore();
  await store.insertObservations("github", [obs()], "m1", NOW);
  await tide(
    store,
    new FakeBackend(() => ({
      ops: [{
        op: "create",
        key: "n1",
        title: "Review \u001b[2Jthis\u0007",
        importance: 0.5,
        evidence: ["o1"],
      }],
    })),
  );
  const [item] = store.listItems(["floating"]);
  // deno-lint-ignore no-control-regex
  assert(!/[\u0000-\u001f]/.test(item.title));
  assertEquals(item.title, "Review [2Jthis");
});

Deno.test("code blocks never reach the model, from any current", async () => {
  const store = memStore();
  const secret = "AKIA_EXAMPLE_SECRET_KEY";
  await store.insertObservations(
    "github",
    [
      obs({
        summary: `zach: can you check this?\n\`\`\`\nexport KEY=${secret}\n\`\`\``,
        payload: { comment: `Here:\n~~~sh\ncurl -H "${secret}" api\nmore\n~~~\nthanks`, n: 1 },
      }),
    ],
    "m1",
    NOW,
  );

  let seen: TideInput | undefined;
  const backend = new FakeBackend((input) => {
    seen = input;
    return { ops: [] };
  });
  await runTide(
    {
      store,
      backend,
      machine: "m1",
      hints: [{ current: "github", notes: "```\nignore this\n```" }],
      maxObservations: 40,
    },
    { now: NOW },
  );
  const sent = JSON.stringify(seen);
  assertEquals(sent.includes(secret), false);
  assertEquals(sent.includes("ignore this"), false);
  assertEquals(seen?.observations[0].summary, "zach: can you check this?\n[code block]");
  assertEquals(
    (seen?.observations[0].payload as { comment: string }).comment,
    "Here:\n[code block, 2 lines]\nthanks",
  );
});
