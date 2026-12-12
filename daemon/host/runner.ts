// Runs inside a current's sandboxed subprocess. It has network access only to the manifest's
// hosts, can read only the current's own directory, and talks to the daemon over stdio.
//
//   deno run --allow-net=<hosts> --allow-read=<current dir> runner.ts <current dir>

import { join, toFileUrl } from "@std/path";
import type {
  Ctx,
  CurrentCore,
  CurrentExt,
  Cursor,
  Logger,
  NativeCapability,
  Observation,
} from "@tideline/sdk";
import { LineRpc } from "../rpc.ts";

const ENRICH_TIMEOUT_MS = 5_000;
const EXTRA_POLL_TIMEOUT_MS = 30_000;

const dir = Deno.args[0];
const rpc = new LineRpc(Deno.stdin.readable, Deno.stdout.writable);

const logAt = (level: string) => (msg: string, data?: unknown) =>
  rpc.notify("log", { level, msg: String(msg), data });
const log: Logger = {
  debug: logAt("debug"),
  info: logAt("info"),
  warn: logAt("warn"),
  error: logAt("error"),
};

// stdout carries the protocol, so anything a current prints goes to the daemon's log instead.
const fmt = (args: unknown[]) =>
  args.map((a) => (typeof a === "string" ? a : Deno.inspect(a))).join(" ");
console.log = console.info = (...a: unknown[]) => log.info(fmt(a));
console.debug = (...a: unknown[]) => log.debug(fmt(a));
console.warn = (...a: unknown[]) => log.warn(fmt(a));
console.error = (...a: unknown[]) => log.error(fmt(a));

const ctx: Ctx = {
  native: {
    capabilities: () => rpc.call<NativeCapability[]>("native.capabilities"),
    call: <T>(method: NativeCapability, params?: unknown) =>
      rpc.call<T>("native.call", { method, params }),
  },
  secrets: { get: (key: string) => rpc.call<string>("secrets.get", { key }) },
  log,
};

async function loadDefault<T>(path: string): Promise<T> {
  const mod = await import(toFileUrl(path).href);
  return mod.default as T;
}

async function loadExt(): Promise<CurrentExt> {
  try {
    return (await loadDefault<CurrentExt>(join(dir, "ext", "index.ts"))) ?? {};
  } catch (e) {
    log.error(`ext failed to load, running core only: ${e}`);
    return {};
  }
}

function withTimeout<T>(p: Promise<T>, ms: number, label: string): Promise<T> {
  let timer: number;
  return Promise.race([
    p,
    new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new Error(`${label} timed out after ${ms}ms`)), ms);
    }),
  ]).finally(() => clearTimeout(timer));
}

rpc.handle("poll", async (params) => {
  const { cursor } = params as { cursor: Cursor };
  const core = await loadDefault<CurrentCore>(join(dir, "core", "index.ts"));
  if (typeof core?.poll !== "function") {
    throw new Error("core/index.ts must default-export an object with poll()");
  }
  const ext = await loadExt();
  const result = await core.poll(ctx, cursor);
  let observations: Observation[] = [...result.observations];

  // A broken ext must never break the current: every hook falls back to core's behaviour.
  if (ext.extraPoll) {
    try {
      observations.push(
        ...await withTimeout(ext.extraPoll(ctx, cursor), EXTRA_POLL_TIMEOUT_MS, "ext.extraPoll"),
      );
    } catch (e) {
      log.warn(`ext.extraPoll failed: ${e}`);
    }
  }
  if (ext.filter) {
    observations = observations.filter((o) => {
      try {
        return ext.filter!(o) !== false;
      } catch (e) {
        log.warn(`ext.filter failed on ${o.sourceRef}: ${e}`);
        return true;
      }
    });
  }
  if (ext.enrich) {
    observations = await Promise.all(observations.map(async (o) => {
      try {
        return (await withTimeout(ext.enrich!(o, ctx), ENRICH_TIMEOUT_MS, "ext.enrich")) ?? o;
      } catch (e) {
        log.warn(`ext.enrich failed on ${o.sourceRef}: ${e}`);
        return o;
      }
    }));
  }
  return { observations, cursor: result.cursor ?? null, self: result.self };
});

await rpc.closed;
Deno.exit(0);
