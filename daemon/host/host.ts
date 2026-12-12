import { fromFileUrl } from "@std/path";
import { TextLineStream } from "@std/streams";
import type {
  IdentityRef,
  Logger,
  NativeBridge,
  NativeCapability,
  Observation,
  PollResult,
} from "@tideline/sdk";
import { LineRpc } from "../rpc.ts";
import { describeErrors, validateObservation } from "../schemas.ts";
import type { SecretStore } from "../secrets.ts";
import type { InstalledCurrent } from "./install.ts";
import { permissionFlags } from "./manifest.ts";

const RUNNER = fromFileUrl(new URL("./runner.ts", import.meta.url));
const SDK_DIR = fromFileUrl(new URL("../../sdk/", import.meta.url));
const CONFIG = fromFileUrl(new URL("../../deno.json", import.meta.url));

const MAX_OBSERVATIONS = 1000;
const MAX_PAYLOAD_BYTES = 32 * 1024;
const MAX_CURSOR_BYTES = 64 * 1024;
/** Environment the subprocess needs to find Deno's module cache. The current itself can't read env. */
const PASSTHROUGH_ENV = ["HOME", "DENO_DIR", "XDG_CACHE_HOME", "TMPDIR", "PATH"];

export interface HostDeps {
  secrets: SecretStore;
  bridge: NativeBridge;
  log: Logger;
  /** The deno binary to run currents with. In the app bundle this is the shipped runtime. */
  denoPath?: string;
  timeoutMs?: number;
}

export class CurrentHost {
  constructor(private deps: HostDeps) {}

  /** Native capabilities the manifest needs that this platform doesn't offer. */
  async missingCapabilities(cur: InstalledCurrent): Promise<NativeCapability[]> {
    const have = await this.deps.bridge.capabilities();
    return cur.manifest.native.filter((c) => !have.includes(c));
  }

  args(cur: InstalledCurrent): string[] {
    return [
      "run",
      "--quiet",
      "--config",
      CONFIG,
      ...permissionFlags(cur.manifest, [cur.dir, SDK_DIR]),
      "--v8-flags=--max-old-space-size=256",
      RUNNER,
      cur.dir,
    ];
  }

  async poll(cur: InstalledCurrent, cursor: PollResult["cursor"]): Promise<PollResult> {
    const missing = await this.missingCapabilities(cur);
    if (missing.length > 0) {
      throw new Error(
        `${cur.id} needs ${missing.join(", ")}, which ${Deno.build.os} doesn't offer`,
      );
    }

    const env: Record<string, string> = { NO_COLOR: "1" };
    for (const k of PASSTHROUGH_ENV) {
      const v = Deno.env.get(k);
      if (v) env[k] = v;
    }
    const child = new Deno.Command(this.deps.denoPath ?? Deno.execPath(), {
      args: this.args(cur),
      cwd: cur.dir,
      stdin: "piped",
      stdout: "piped",
      stderr: "piped",
      clearEnv: true,
      env,
    }).spawn();

    const stderrTail: string[] = [];
    const stderrDone = (async () => {
      const lines = child.stderr.pipeThrough(new TextDecoderStream()).pipeThrough(
        new TextLineStream(),
      );
      for await (const line of lines) {
        if (!line.trim()) continue;
        stderrTail.push(line);
        if (stderrTail.length > 20) stderrTail.shift();
        this.deps.log.warn(`[${cur.id}] ${line}`);
      }
    })();

    const rpc = new LineRpc(child.stdout, child.stdin);
    this.#serve(rpc, cur);

    const timeoutMs = this.deps.timeoutMs ?? 120_000;
    let timer: number | undefined;
    let raw: unknown;
    let failure: unknown;
    try {
      raw = await Promise.race([
        rpc.call<unknown>("poll", { cursor }),
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => {
            child.kill("SIGKILL");
            reject(new Error(`${cur.id} poll timed out after ${timeoutMs / 1000}s`));
          }, timeoutMs);
        }),
      ]);
    } catch (e) {
      failure = e;
    } finally {
      clearTimeout(timer);
    }

    // Close stdin first: the runner exits when it does, and only then does stderr end.
    await rpc.close();
    let exitTimer: number | undefined;
    const exited = await Promise.race([
      child.status.then(() => true),
      new Promise<boolean>((r) => (exitTimer = setTimeout(() => r(false), 5000))),
    ]);
    clearTimeout(exitTimer);
    if (!exited) {
      try {
        child.kill("SIGKILL");
      } catch { /* already gone */ }
      await child.status;
    }
    await stderrDone.catch(() => {});

    if (failure !== undefined) {
      const tail = stderrTail.length ? `\n${stderrTail.slice(-5).join("\n")}` : "";
      throw new Error(`${failure instanceof Error ? failure.message : failure}${tail}`);
    }
    return this.#validate(cur, raw);
  }

  #serve(rpc: LineRpc, cur: InstalledCurrent): void {
    const { secrets, bridge, log } = this.deps;
    rpc.handle("secrets.get", async (params) => {
      const key = (params as { key?: unknown })?.key;
      if (typeof key !== "string" || !cur.manifest.secrets.includes(key)) {
        throw new Error(`secret "${key}" is not listed in ${cur.id}'s manifest`);
      }
      const value = await secrets.get(cur.id, key);
      if (value === undefined) {
        throw new Error(
          `no secret "${key}" for ${cur.id}; set it with: tideline secret set ${cur.id} ${key}`,
        );
      }
      return value;
    });
    rpc.handle("native.capabilities", async () => {
      const have = await bridge.capabilities();
      return cur.manifest.native.filter((c) => have.includes(c));
    });
    rpc.handle("native.call", (params) => {
      const { method, params: p } = params as { method: NativeCapability; params?: unknown };
      if (!cur.manifest.native.includes(method)) {
        throw new Error(`${method} is not listed in ${cur.id}'s manifest`);
      }
      return bridge.call(method, p);
    });
    rpc.handle("log", (params) => {
      const { level, msg } = params as { level: keyof Logger; msg: string };
      const fn = log[level] ?? log.info;
      fn.call(log, `[${cur.id}] ${msg}`);
    });
  }

  /** The subprocess runs agent-editable code, so its output is checked like any untrusted input. */
  #validate(cur: InstalledCurrent, raw: unknown): PollResult {
    const r = raw as Partial<PollResult> | null;
    if (!r || typeof r !== "object" || !Array.isArray(r.observations)) {
      throw new Error(`${cur.id} returned something that isn't a poll result`);
    }
    const observations: Observation[] = [];
    let dropped = 0;
    for (const o of r.observations.slice(0, MAX_OBSERVATIONS)) {
      if (!validateObservation(o)) {
        dropped++;
        this.deps.log.warn(
          `[${cur.id}] dropped observation: ${describeErrors(validateObservation.errors)}`,
        );
        continue;
      }
      const obs = o as unknown as Observation;
      if (JSON.stringify(obs.payload ?? null).length > MAX_PAYLOAD_BYTES) {
        dropped++;
        this.deps.log.warn(`[${cur.id}] dropped ${obs.sourceRef}: payload over 32KB`);
        continue;
      }
      observations.push({ ...obs, payload: obs.payload ?? null });
    }
    if (r.observations.length > MAX_OBSERVATIONS) {
      this.deps.log.warn(
        `[${cur.id}] returned ${r.observations.length} observations; kept ${MAX_OBSERVATIONS}`,
      );
    }

    const cursor = r.cursor ?? null;
    if (cursor !== null && (typeof cursor !== "object" || Array.isArray(cursor))) {
      throw new Error(`${cur.id} returned a cursor that isn't an object`);
    }
    if (JSON.stringify(cursor).length > MAX_CURSOR_BYTES) {
      throw new Error(`${cur.id} returned a cursor over 64KB`);
    }

    const self = (Array.isArray(r.self) ? r.self : []).filter((s): s is IdentityRef =>
      typeof s?.system === "string" && typeof s?.handle === "string" && s.handle.length > 0 &&
      s.handle.length <= 200 && /^[a-z0-9-]{1,40}$/.test(s.system)
    );
    if (dropped > 0) this.deps.log.warn(`[${cur.id}] dropped ${dropped} invalid observations`);
    return { observations, cursor, self };
  }
}
