import { assertEquals, assertNotEquals } from "@std/assert";
import { Store } from "../daemon/store/store.ts";
import { memStore, NOW, obs } from "./helpers.ts";

Deno.test("observations are deduplicated on (sourceRef, content)", async () => {
  const store = memStore();
  const a = obs();
  const b = obs({ sourceRef: "github:issue/acme/app#2" });
  assertEquals((await store.insertObservations("github", [a, b], "m1", NOW)).inserted, 2);
  // Same content again, e.g. an overlapping poll window: nothing new.
  assertEquals((await store.insertObservations("github", [a, b], "m1", NOW)).inserted, 0);
  // Same thread, new content: a new observation.
  assertEquals(
    (await store.insertObservations("github", [{ ...a, summary: "a new comment" }], "m1", NOW))
      .inserted,
    1,
  );
  assertEquals(store.untidedObservations(10).length, 3);
});

Deno.test("every synced table uses a text primary key, as the session extension needs", () => {
  const store = memStore();
  const local = new Set(["cursors", "item_aliases", "schema_migrations"]);
  const tables = store.db.prepare(
    "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
  ).all() as { name: string }[];
  for (const { name } of tables) {
    if (local.has(name)) continue;
    const pk = store.db.prepare(`PRAGMA table_info(${name})`).all()
      .filter((c) => Number((c as { pk: number }).pk) > 0) as { type: string }[];
    assertNotEquals(pk.length, 0, `${name} has no primary key`);
    for (const col of pk) assertEquals(col.type, "TEXT", `${name} has a non-text key`);
  }
});

Deno.test("a long-lived connection keeps seeing other processes' writes", async () => {
  const path = `${await Deno.makeTempDir({ prefix: "tl-store-" })}/t.db`;
  const daemon = Store.open(path);
  assertEquals(daemon.getSetting("x"), null); // a single-row read must not pin a snapshot
  const cli = Store.open(path);
  cli.setSetting("x", "1");
  cli.close();
  assertEquals(daemon.getSetting("x"), "1");
  daemon.close();
});

Deno.test("aliases are stable short numbers", () => {
  const store = memStore();
  const a = store.createItem({ title: "A", importance: 0.5, lastEvidenceAt: NOW.toISOString() });
  const b = store.createItem({ title: "B", importance: 0.5, lastEvidenceAt: NOW.toISOString() });
  assertEquals(store.alias(a), 1);
  assertEquals(store.alias(b), 2);
  assertEquals(store.alias(a), 1);
  assertEquals(store.itemByAlias(2)?.title, "B");
  // Looking items up many times must not leave gaps before the next one.
  for (let i = 0; i < 5; i++) store.listItems(["floating"]);
  const c = store.createItem({ title: "C", importance: 0.5, lastEvidenceAt: NOW.toISOString() });
  assertEquals(store.alias(c), 3);
});

Deno.test("actions are logged and change the item's status together", () => {
  const store = memStore();
  const id = store.createItem({ title: "A", importance: 0.5, lastEvidenceAt: NOW.toISOString() });
  assertEquals(store.recordAction(id, "keep", "m1", NOW), "kept");
  assertEquals(store.recordAction(id, "done", "m1", NOW), "done");
  assertEquals(store.getItem(id)?.status, "done");
  assertNotEquals(store.getItem(id)?.closedAt, null);
  const kinds = store.db.prepare("SELECT kind FROM actions ORDER BY id").all()
    .map((r) => (r as { kind: string }).kind);
  assertEquals(kinds, ["keep", "done"]);
});

Deno.test("ensureSelf claims identities first filed under someone else", () => {
  const store = memStore();
  const orphan = store.ensurePerson({ system: "github", handle: "orta" }, NOW);
  const self = store.ensureSelf([{ system: "github", handle: "orta" }], NOW);
  assertNotEquals(orphan, self);
  assertEquals(store.personIdFor({ system: "github", handle: "orta" }), self);
  assertEquals(store.selfIdentities(), [{ system: "github", handle: "orta" }]);
});
