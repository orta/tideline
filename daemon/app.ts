import { join } from "@std/path";
import type { Logger } from "@tideline/sdk";
import { type Config, gitFolders, loadConfig, machineId, type TideBackendName } from "./config.ts";
import { washOut } from "./fade.ts";
import { CurrentHost } from "./host/host.ts";
import { type InstalledCurrent, listInstalled } from "./host/install.ts";
import { consoleLogger } from "./log.ts";
import { AppBridge } from "./native/bridge.ts";
import { gitPushes } from "./native/git.ts";
import { ensureDirs, type Paths, resolvePaths } from "./paths.ts";
import { FileSecretStore, type SecretStore } from "./secrets.ts";
import { Store } from "./store/store.ts";
import { ClaudeCliBackend, findClaude } from "./tide/claude_cli.ts";
import { FakeBackend } from "./tide/fake.ts";
import { runTide, type TideOutcome } from "./tide/tide.ts";
import type { TideBackend } from "./tide/types.ts";
import { errorMessage, truncate } from "./util.ts";

export interface PollReport {
  inserted: number;
  seen: number;
  /** Who the current polled as, from its `self` identities. */
  account: string | null;
}

/** Longest secret the app or CLI may store. */
const MAX_SECRET_LENGTH = 4096;
/** How long a failed lookup of `claude` is remembered before looking again. */
const CLAUDE_RECHECK_MS = 60_000;

/** Everything a command or the daemon needs, opened once. */
export class Tideline {
  #polls = new Map<string, Promise<PollReport>>();
  #claude: { path: string | null; at: number } | null = null;

  private constructor(
    readonly paths: Paths,
    readonly config: Config,
    readonly machine: string,
    readonly store: Store,
    readonly secrets: SecretStore,
    readonly bridge: AppBridge,
    readonly host: CurrentHost,
    readonly log: Logger,
  ) {}

  static async open(opts: { log?: Logger; paths?: Paths } = {}): Promise<Tideline> {
    const paths = opts.paths ?? resolvePaths();
    await ensureDirs(paths);
    const config = await loadConfig(paths);
    const machine = await machineId(paths);
    const store = Store.open(paths.db);
    // The first machine to open the database runs tides until told otherwise.
    if (!store.getSetting("tide_machine")) store.setSetting("tide_machine", machine);
    const log = opts.log ?? consoleLogger();
    const secrets = new FileSecretStore(paths.secretsFile);
    const bridge = new AppBridge({
      "git.pushes": async (params) =>
        gitPushes(await gitFolders(paths), (params ?? {}) as { sinceMs?: number; limit?: number }),
    });
    const host = new CurrentHost({ secrets, bridge, log });
    return new Tideline(paths, config, machine, store, secrets, bridge, host, log);
  }

  close(): void {
    this.store.close();
  }

  isTideMachine(): boolean {
    return this.store.getSetting("tide_machine") === this.machine;
  }

  currents(): Promise<InstalledCurrent[]> {
    return listInstalled(this.paths);
  }

  /**
   * Polls one current and stores what's new. Polls of the same current wait their turn, so the
   * scheduler and the app's "check this token" never interleave cursors. `fresh` starts over
   * without the saved cursor: after a token change it may be a different account. Errors are
   * recorded against the current, then thrown.
   */
  poll(cur: InstalledCurrent, opts: { fresh?: boolean } = {}): Promise<PollReport> {
    const before = this.#polls.get(cur.id);
    const run = (before ?? Promise.resolve()).catch(() => {}).then(() => this.#poll(cur, opts));
    this.#polls.set(cur.id, run);
    run.catch(() => {}).finally(() => {
      if (this.#polls.get(cur.id) === run) this.#polls.delete(cur.id);
    });
    return run;
  }

  async #poll(cur: InstalledCurrent, opts: { fresh?: boolean }): Promise<PollReport> {
    const now = new Date();
    if (opts.fresh) this.store.forgetCursor(cur.id);
    const previous = this.store.getCursor(cur.id)?.cursor ?? null;
    try {
      const res = await this.host.poll(cur, previous);
      if (res.self?.length) this.store.ensureSelf(res.self, now);
      const { inserted } = await this.store.insertObservations(
        cur.id,
        res.observations,
        this.machine,
        now,
      );
      const account = res.self?.[0]?.name ?? res.self?.[0]?.handle ?? null;
      this.store.saveCursor(cur.id, res.cursor, now.toISOString(), account);
      return { inserted, seen: res.observations.length, account };
    } catch (e) {
      this.store.recordPollError(cur.id, errorMessage(e), now.toISOString());
      throw e;
    }
  }

  /**
   * Stores a secret a current's manifest asks for, from the app or the CLI. Surrounding
   * whitespace (a pasted newline) is dropped. Returns whether the value changed, in which case the
   * current should start over with a fresh poll.
   */
  async setSecret(
    cur: InstalledCurrent,
    key: string,
    value: string,
  ): Promise<{ changed: boolean }> {
    if (!cur.manifest.secrets.includes(key)) {
      throw new Error(`${cur.manifest.name} doesn't use a secret called ${key}`);
    }
    const v = value.trim();
    if (!v) throw new Error("The value is empty");
    if (v.length > MAX_SECRET_LENGTH) throw new Error("That's too long to be a token");
    // deno-lint-ignore no-control-regex
    if (/[\u0000-\u001f\u007f]/.test(v)) {
      throw new Error("The value has line breaks or control characters");
    }
    const changed = (await this.secrets.get(cur.id, key)) !== v;
    if (changed) await this.secrets.set(cur.id, key, v);
    return { changed };
  }

  /** Secrets the manifest lists that haven't been set. Until they are, the current waits. */
  async missingSecrets(cur: InstalledCurrent): Promise<string[]> {
    const missing = [];
    for (const key of cur.manifest.secrets) {
      if (await this.secrets.get(cur.id, key) === undefined) missing.push(key);
    }
    return missing;
  }

  /** Where `claude` is: from config, or the login shell (looked up again a minute after a miss). */
  async claudePath(): Promise<string | null> {
    if (this.config.claudePath) return this.config.claudePath;
    const now = Date.now();
    const known = this.#claude;
    if (known && (known.path || now - known.at < CLAUDE_RECHECK_MS)) return known.path;
    const path = await findClaude();
    this.#claude = { path, at: now };
    return path;
  }

  /**
   * What the tide should know about each current: core/HINT.md (first-party, how to read its
   * observations) and ext/NOTES.md (this install's quirks, minus the untouched template).
   */
  async hints(): Promise<{ current: string; notes: string }[]> {
    const read = (path: string) => Deno.readTextFile(path).catch(() => "");
    const out = [];
    for (const cur of await this.currents()) {
      const core = (await read(join(cur.dir, "core", "HINT.md"))).trim();
      const notes = (await read(join(cur.dir, "ext", "NOTES.md"))).split("\n").filter((l) =>
        !l.startsWith("# ") && !l.startsWith("What is unusual about this user's setup.")
      ).join("\n").trim();
      const text = [core, notes].filter(Boolean).join("\n\n");
      if (text) out.push({ current: cur.id, notes: truncate(text, 3000) });
    }
    return out;
  }

  async backend(name?: TideBackendName, model?: string): Promise<TideBackend> {
    const choice = name ?? this.config.tide.backend;
    if (choice === "fake") return new FakeBackend();
    const claudePath = await this.claudePath();
    if (!claudePath) {
      if (choice === "claude-cli") throw new Error("claude not found on your login shell's PATH");
      this.log.warn("claude not found; using the fake tide backend (groups by source, no LLM)");
      return new FakeBackend();
    }
    return new ClaudeCliBackend({
      claudePath,
      model: model ?? this.config.tide.model,
      cwd: this.paths.tideWorkDir,
      maxBudgetUsd: this.config.tide.maxBudgetUsd,
      timeoutMs: this.config.tide.timeoutSeconds * 1000,
    });
  }

  async tide(
    opts: { backend?: TideBackend; dryRun?: boolean } = {},
  ): Promise<TideOutcome | null> {
    const lowPriority = (await this.currents()).filter((c) => c.manifest.priority === "low")
      .map((c) => c.id);
    const outcome = await runTide({
      store: this.store,
      backend: opts.backend ?? await this.backend(),
      machine: this.machine,
      hints: await this.hints(),
      maxObservations: this.config.tide.maxObservations,
      lowPriority,
      log: this.log,
    }, { dryRun: opts.dryRun });
    if (!opts.dryRun) {
      for (const item of washOut(this.store)) {
        this.log.info(`washed out #${item.alias} ${item.title}`);
      }
    }
    return outcome;
  }
}
