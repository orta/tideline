import { assertEquals, assertRejects, assertStringIncludes } from "@std/assert";
import { copy, exists } from "@std/fs";
import { fromFileUrl, join } from "@std/path";
import type { Logger } from "@tideline/sdk";
import { CurrentHost } from "../daemon/host/host.ts";
import { installBundled, type InstalledCurrent, listInstalled } from "../daemon/host/install.ts";
import { readManifest } from "../daemon/host/manifest.ts";
import { NullBridge } from "../daemon/native/bridge.ts";
import { resolvePaths } from "../daemon/paths.ts";
import { MemorySecretStore } from "../daemon/secrets.ts";

const FIXTURES = fromFileUrl(new URL("./fixtures/currents/", import.meta.url));

function recordingLogger(lines: string[]): Logger {
  const push = (msg: string) => lines.push(msg);
  return { debug: push, info: push, warn: push, error: push };
}

async function probe(): Promise<{ cur: InstalledCurrent; host: CurrentHost; logs: string[] }> {
  const dir = await Deno.makeTempDir({ prefix: "tideline-probe-" });
  await copy(join(FIXTURES, "probe"), dir, { overwrite: true });
  const secrets = new MemorySecretStore();
  await secrets.set("probe", "token", "s3cret");
  const logs: string[] = [];
  const host = new CurrentHost({
    secrets,
    bridge: new NullBridge(),
    log: recordingLogger(logs),
    timeoutMs: 60_000,
  });
  return {
    cur: { id: "probe", dir, manifest: await readManifest(join(dir, "manifest.json")) },
    host,
    logs,
  };
}

Deno.test("a current runs sandboxed: only its manifest's host, secrets and files", async () => {
  const { cur, host, logs } = await probe();
  const result = await host.poll(cur, { n: 41 });

  assertEquals(result.cursor, { n: 42 });
  assertEquals(result.self, [{ system: "probe", handle: "me" }]);
  // The invalid observation was dropped; the valid one went through the ext.
  assertEquals(result.observations.length, 1);
  const [o] = result.observations;
  assertEquals(o.summary, "token has 6 chars (enriched)");

  const probes = o.payload as Record<string, string>;
  for (const [name, outcome] of Object.entries(probes)) {
    if (outcome === "allowed") throw new Error(`sandbox allowed ${name}`);
  }
  assertEquals(await exists(join(cur.dir, "probe.txt")), false);

  const log = logs.join("\n");
  assertStringIncludes(log, "printing must not corrupt the protocol");
  assertStringIncludes(log, "ext.filter failed");
  assertStringIncludes(log, "dropped");
});

Deno.test("a crashing core surfaces as an error, not a hang", async () => {
  const { cur, host } = await probe();
  await assertRejects(() => host.poll(cur, { crash: true }), Error, "core exploded");
});

Deno.test("install scaffolds ext once and holds back manifests that ask for more", async () => {
  const home = await Deno.makeTempDir({ prefix: "tideline-home-" });
  const paths = resolvePaths({ get: (k) => (k === "TIDELINE_HOME" ? home : undefined) });
  await Deno.mkdir(paths.currents, { recursive: true });
  const bundled = await Deno.makeTempDir({ prefix: "tideline-bundled-" });
  await copy(join(FIXTURES, "probe"), join(bundled, "probe"), { overwrite: true });
  await Deno.remove(join(bundled, "probe", "ext"), { recursive: true });

  assertEquals(await installBundled(paths, bundled), [{ id: "probe", action: "installed" }]);
  const extFile = join(paths.currents, "probe", "ext", "index.ts");
  await Deno.writeTextFile(extFile, "export default {}; // edited by the improver");

  const manifestPath = join(bundled, "probe", "manifest.json");
  const m = JSON.parse(await Deno.readTextFile(manifestPath));
  m.net.push("evil.example.com");
  await Deno.writeTextFile(manifestPath, JSON.stringify(m));

  assertEquals(await installBundled(paths, bundled), [
    { id: "probe", action: "needs-approval", changes: ["network: evil.example.com"] },
  ]);
  const [installed] = await listInstalled(paths);
  assertEquals(installed.manifest.net, ["api.github.com"]);
  assertStringIncludes(await Deno.readTextFile(extFile), "edited by the improver");
});

Deno.test("paths follow each platform's conventions", () => {
  const env = (vars: Record<string, string>) => ({ get: (k: string) => vars[k] });
  assertEquals(
    resolvePaths(env({ HOME: "/Users/a" }), "darwin").db,
    "/Users/a/Library/Application Support/Tideline/tideline.db",
  );
  const linux = resolvePaths(env({ HOME: "/home/a" }), "linux");
  assertEquals(linux.db, "/home/a/.local/share/tideline/tideline.db");
  assertEquals(linux.configFile, "/home/a/.config/tideline/config.json");
  assertEquals(
    resolvePaths(env({ HOME: "/home/a", XDG_DATA_HOME: "/data" }), "linux").currents,
    "/data/tideline/currents",
  );
  assertEquals(resolvePaths(env({ TIDELINE_HOME: "/tmp/t" }), "linux").db, "/tmp/t/tideline.db");
  // The daemon changes directory when it starts, so a relative home is pinned first.
  assertEquals(
    resolvePaths(env({ TIDELINE_HOME: "scratch" }), "linux").state,
    `${Deno.cwd()}/scratch`,
  );
});
