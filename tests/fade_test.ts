import { assert, assertEquals } from "@std/assert";
import { visibility, WASH_OUT_BELOW, washOut } from "../daemon/fade.ts";
import { memStore, NOW } from "./helpers.ts";

const hoursAgo = (h: number) => new Date(NOW.getTime() - h * 3_600_000).toISOString();
const base = {
  importance: 0.5,
  lastEvidenceAt: hoursAgo(0),
  evidenceCount: 1,
  hasRequester: false,
  dismissRate: 0,
};

Deno.test("visibility fades with time, faster for unimportant items", () => {
  const fresh = visibility(base, NOW);
  const dayOld = visibility({ ...base, lastEvidenceAt: hoursAgo(24) }, NOW);
  assert(dayOld < fresh);
  assertEquals(fresh, 0.5);

  // An importance 0.5 item lasts about six days; a marginal one a day or two.
  assert(visibility({ ...base, lastEvidenceAt: hoursAgo(24 * 5) }, NOW) > WASH_OUT_BELOW);
  assert(visibility({ ...base, lastEvidenceAt: hoursAgo(24 * 7) }, NOW) < WASH_OUT_BELOW);
  assert(
    visibility({ ...base, importance: 0.15, lastEvidenceAt: hoursAgo(48) }, NOW) < WASH_OUT_BELOW,
  );
});

Deno.test("evidence, people and dismissals move visibility", () => {
  const v = visibility(base, NOW);
  assert(visibility({ ...base, evidenceCount: 4 }, NOW) > v);
  assert(visibility({ ...base, hasRequester: true }, NOW) > v);
  assert(visibility({ ...base, dismissRate: 0.8 }, NOW) < v);
});

Deno.test("washOut retires faded floating items and leaves kept ones alone", () => {
  const store = memStore();
  const old = store.createItem({ title: "old", importance: 0.2, lastEvidenceAt: hoursAgo(96) });
  const keptOld = store.createItem({
    title: "kept",
    importance: 0.2,
    lastEvidenceAt: hoursAgo(96),
  });
  const fresh = store.createItem({ title: "fresh", importance: 0.2, lastEvidenceAt: hoursAgo(1) });
  store.recordAction(keptOld, "keep", "m1", new Date(hoursAgo(90)));

  assertEquals(washOut(store, NOW).map((i) => i.title), ["old"]);
  assertEquals(store.getItem(old)?.status, "washed_out");
  assertEquals(store.getItem(keptOld)?.status, "kept");
  assertEquals(store.getItem(fresh)?.status, "floating");
});
