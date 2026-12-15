import { assert, assertEquals, assertRejects } from "@std/assert";
import { exists } from "@std/fs";
import { fromFileUrl } from "@std/path";
import type { Logger } from "@tideline/sdk";
import { Tideline } from "../daemon/app.ts";
import { installBundled } from "../daemon/host/install.ts";
import { resolvePaths } from "../daemon/paths.ts";
import { LineRpc } from "../daemon/rpc.ts";
import { Scheduler } from "../daemon/scheduler.ts";
import { AlreadyRunning, DaemonServer } from "../daemon/server.ts";
import { Store } from "../daemon/store/store.ts";
import { FakeBackend } from "../daemon/tide/fake.ts";
import type { CurrentView, ItemContext, LineEntry, StatusView } from "../daemon/views.ts";
import { obs } from "./helpers.ts";

const silent: Logger = { debug() {}, info() {}, warn() {}, error() {} };

async function openApp(): Promise<Tideline> {
  const home = await Deno.makeTempDir({ prefix: "tl-" });
  return Tideline.open({
    paths: resolvePaths({ get: (k) => (k === "TIDELINE_HOME" ? home : undefined) }),
    log: silent,
  });
}

async function waitFor(check: () => boolean, ms = 4000): Promise<void> {
  const until = Date.now() + ms;
  while (!check()) {
    if (Date.now() > until) throw new Error("timed out waiting");
    await new Promise((r) => setTimeout(r, 10));
  }
}

async function connect(app: Tideline) {
  const conn = await Deno.connect({ transport: "unix", path: app.paths.socket });
  const client = new LineRpc(conn.readable, conn.writable);
  const changes: number[] = [];
  const nativeCalls: unknown[] = [];
  client.handle("items.changed", () => void changes.push(Date.now()));
  client.handle("native.capabilities", () => ["notify"]);
  client.handle("native.call", (p) => {
    nativeCalls.push(p);
    return null;
  });
  return { client, changes, nativeCalls };
}

Deno.test("the app connects, works the line, and serves native calls back", async () => {
  const app = await openApp();
  await app.store.insertObservations("github", [
    obs(),
    obs({
      sourceRef: "github:issue/acme/app#7",
      payload: { url: "https://github.com/acme/app/issues/7" },
    }),
  ], app.machine);
  await app.tide({ backend: new FakeBackend() });

  const server = await DaemonServer.start(app, new Scheduler(app));
  await assertRejects(() => DaemonServer.start(app, new Scheduler(app)), AlreadyRunning);
  assertEquals((await Deno.stat(app.paths.socket)).mode! & 0o777, 0o600);

  const { client, changes, nativeCalls } = await connect(app);
  const hello = await client.call<{ machine: string }>("hello", { client: "app" });
  assertEquals(hello.machine, app.machine);

  // The daemon can now reach the app's native features, beside the ones it serves itself.
  assertEquals(await app.bridge.capabilities(), ["git.pushes", "notify"]);
  await app.bridge.call("notify", { title: "hi" });
  assertEquals(nativeCalls, [{ method: "notify", params: { title: "hi" } }]);

  const line = await client.call<{ floating: LineEntry[]; kept: LineEntry[] }>("line");
  assertEquals(line.floating.length, 2);
  assertEquals(typeof line.floating[0].visibility, "number");

  // Looking into an item shows the observations behind it, with their links.
  const contexts = await Promise.all(
    line.floating.map((e) => client.call<ItemContext>("item.context", { id: e.id })),
  );
  assertEquals(contexts.map((c) => [c.evidence.length, c.evidenceCount]), [[1, 1], [1, 1]]);
  assertEquals(contexts.map((c) => c.evidence[0].current), ["github", "github"]);
  assertEquals(
    contexts.map((c) => c.evidence[0].url ?? "none").sort(),
    ["https://github.com/acme/app/issues/7", "none"],
  );
  await assertRejects(() => client.call("item.context", { id: "nope" }), Error, "no item");

  const kept = await client.call<{ status: string }>("act", {
    id: line.floating[0].id,
    kind: "keep",
  });
  assertEquals(kept.status, "kept");
  const added = await client.call<LineEntry>("submit", { text: "Call the plumber\u001b[2J" });
  assertEquals([added.title, added.status], ["Call the plumber[2J", "kept"]);

  const after = await client.call<{ floating: LineEntry[]; kept: LineEntry[] }>("line");
  assertEquals([after.floating.length, after.kept.length], [1, 2]);
  await waitFor(() => changes.length >= 2);

  await assertRejects(() => client.call("act", { id: "nope", kind: "keep" }), Error, "no item");
  await assertRejects(() => client.call("act", { id: added.id, kind: "explode" }), Error);
  assertEquals((await client.call<StatusView>("status")).pending, 0);

  await client.close();
  await waitFor(() => !app.bridge.connected);
  await server.close();
  await client.closed;
  assertEquals(await exists(app.paths.socket), false);
  app.close();
});

Deno.test("changes made by another process reach connected clients", async () => {
  const app = await openApp();
  const server = await DaemonServer.start(app, new Scheduler(app));
  const { client, changes } = await connect(app);
  await client.call("hello", { client: "cli" });

  const other = Store.open(app.paths.db); // e.g. `tideline keep 3` in a terminal
  other.createItem({
    title: "from the CLI",
    importance: 0.5,
    lastEvidenceAt: new Date().toISOString(),
  });
  other.close();
  await waitFor(() => changes.length > 0);

  await client.close();
  await server.close();
  await client.closed;
  app.close();
});

Deno.test("important new items are announced through the app", async () => {
  const app = await openApp();
  const calls: unknown[] = [];
  app.bridge.capabilities = () => Promise.resolve(["notify"]);
  app.bridge.call = <T>(method: string, params?: unknown) => {
    calls.push({ method, params });
    return Promise.resolve(null as T);
  };
  await app.store.insertObservations(
    "github",
    [obs(), obs({ sourceRef: "github:pr/acme/app#2" })],
    app.machine,
  );
  const backend = new FakeBackend(() => ({
    ops: [
      { op: "create", key: "n1", title: "Review acme/app#1", importance: 0.9, evidence: ["o1"] },
      { op: "create", key: "n2", title: "Glance at acme/app#2", importance: 0.3, evidence: ["o2"] },
    ],
  }));
  let changed = 0;
  const scheduler = new Scheduler(app, { changed: () => changed++ }, backend);
  await scheduler.tick(new Date(), { poll: false, tide: true });

  assertEquals(changed, 1);
  assertEquals(calls.length, 1);
  const call = calls[0] as { method: string; params: { title: string } };
  assertEquals([call.method, call.params.title], ["notify", "Review acme/app#1"]);
  assert(app.store.untidedObservations(10).length === 0);
  app.close();
});

Deno.test("the app sets a current's secret and hears straight away whether it works", async () => {
  const app = await openApp();
  await installBundled(
    app.paths,
    fromFileUrl(new URL("./fixtures/login-currents/", import.meta.url)),
  );
  const server = await DaemonServer.start(app, new Scheduler(app));
  const { client } = await connect(app);
  await client.call("hello", { client: "app" });
  const login = async () =>
    (await client.call<StatusView>("status")).currents.find((c) => c.id === "login")!;

  const before: CurrentView = await login();
  assertEquals(before.missing, ["secret token"]);
  assertEquals(before.secrets, [
    {
      key: "token",
      set: false,
      label: "Token",
      help: "Starts with good-.",
      url: null,
      importFrom: "gh",
    },
  ]);

  const set = (value: string, key = "token", current = "login") =>
    client.call<{ ok: boolean; account: string | null; error: string | null }>("secrets.set", {
      current,
      key,
      value,
    });
  await assertRejects(() => set("good-ana", "password"), Error, "doesn't use a secret");
  await assertRejects(() => set("good-ana", "token", "nope"), Error, "no current nope");
  await assertRejects(() => set("good-ana\nrm -rf"), Error, "line breaks");
  await assertRejects(() => set("   "), Error, "empty");

  const bad = await set("bad");
  assertEquals(bad.ok, false);
  assert(bad.error?.includes("Bad credentials"));
  assertEquals((await login()).lastError?.includes("Bad credentials"), true);

  assertEquals(await set("good-ana\n"), { ok: true, account: "ana", error: null });
  const after = await login();
  assertEquals([after.missing, after.secrets[0].set, after.account], [[], true, "ana"]);
  assertEquals(after.lastError, null);
  assertEquals(await app.secrets.get("login", "token"), "good-ana");

  // A different token may be a different account: the current starts over and finds out.
  assertEquals((await set("good-bo")).account, "bo");
  // The same token again keeps the cursor.
  await set("good-bo");
  assertEquals(app.store.getCursor("login")?.cursor, { me: "bo", polls: 2 });

  // No method hands the secret back.
  const everything = JSON.stringify([await client.call("status"), await client.call("line")]);
  assertEquals(everything.includes("good-bo"), false);

  await client.close();
  await server.close();
  await client.closed;
  app.close();
});

Deno.test("polls of one current take turns", async () => {
  const app = await openApp();
  await installBundled(
    app.paths,
    fromFileUrl(new URL("./fixtures/login-currents/", import.meta.url)),
  );
  const [cur] = await app.currents();
  await app.secrets.set("login", "token", "good-ana");
  // Run together, each poll must see the cursor the one before it saved.
  await Promise.all([app.poll(cur), app.poll(cur), app.poll(cur, { fresh: true }), app.poll(cur)]);
  assertEquals(app.store.getCursor("login")?.cursor, { me: "ana", polls: 2 });
  app.close();
});
