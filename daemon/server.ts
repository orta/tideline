// The daemon's Unix socket. Clients speak the same line-delimited JSON-RPC as currents do.
// The macOS app connects here, says hello as "app", and from then on serves native.* calls back
// to the daemon over the same connection while calling line/act/submit itself.

import type { Tideline } from "./app.ts";
import { gitFolders, setGitFolders } from "./config.ts";
import type { InstalledCurrent } from "./host/install.ts";
import { findRepos } from "./native/git.ts";
import { LineRpc } from "./rpc.ts";
import type { Scheduler } from "./scheduler.ts";
import type { ActionKind } from "./store/store.ts";
import { clean, errorMessage, truncate } from "./util.ts";
import { VERSION } from "./version.ts";
import { itemContext, lineEntry, lineView, statusView } from "./views.ts";

/** Exit code for `tideline daemon` when another daemon already owns the socket. */
export const ALREADY_RUNNING_EXIT = 3;
const WATCH_MS = 2_000;
const MAX_SOCKET_PATH = 103; // sun_path is 104 bytes on macOS, including the terminator

export class AlreadyRunning extends Error {}

const ACTIONS: ActionKind[] = ["keep", "dismiss", "done", "reopen"];

export class DaemonServer {
  #clients = new Set<LineRpc>();
  #listener: Deno.Listener;
  #watch: number;
  #dataVersion: number;

  private constructor(
    private app: Tideline,
    private scheduler: Scheduler,
    listener: Deno.Listener,
  ) {
    this.#listener = listener;
    this.#dataVersion = app.store.dataVersion();
    // Commits from other processes (the CLI) don't come through here; notice them anyway.
    this.#watch = setInterval(() => {
      const v = this.app.store.dataVersion();
      if (v !== this.#dataVersion) {
        this.#dataVersion = v;
        this.changed();
      }
    }, WATCH_MS);
    this.#accept();
  }

  static async start(app: Tideline, scheduler: Scheduler): Promise<DaemonServer> {
    const path = app.paths.socket;
    if (new TextEncoder().encode(path).length > MAX_SOCKET_PATH) {
      throw new Error(`Socket path is too long for a Unix socket: ${path}`);
    }
    if (await isLive(path)) {
      throw new AlreadyRunning(`A Tideline daemon is already running (${path})`);
    }
    await Deno.remove(path).catch(() => {}); // stale, from a daemon that didn't shut down
    const listener = Deno.listen({ transport: "unix", path });
    await Deno.chmod(path, 0o600);
    return new DaemonServer(app, scheduler, listener);
  }

  get clientCount(): number {
    return this.#clients.size;
  }

  /** Tells every client the line changed, so they re-fetch it. */
  changed(): void {
    for (const c of this.#clients) c.notify("items.changed");
  }

  async close(): Promise<void> {
    clearInterval(this.#watch);
    try {
      this.#listener.close();
    } catch { /* already closed */ }
    await Promise.all([...this.#clients].map((c) => c.close()));
    await Deno.remove(this.app.paths.socket).catch(() => {});
  }

  async #accept(): Promise<void> {
    try {
      for await (const conn of this.#listener) this.#serve(conn);
    } catch {
      // listener closed
    }
  }

  #serve(conn: Deno.Conn): void {
    const { app } = this;
    const rpc = new LineRpc(conn.readable, conn.writable);
    let isApp = false;
    this.#clients.add(rpc);
    rpc.closed.then(() => {
      this.#clients.delete(rpc);
      if (isApp) {
        app.bridge.detach(rpc);
        app.log.info("app disconnected");
      }
    });

    rpc.handle("hello", (params) => {
      const { client } = (params ?? {}) as { client?: string };
      if (client === "app") {
        isApp = true;
        app.bridge.attach(rpc);
        app.log.info("app connected");
        // Currents that need the app (Signal) were skipped until now; poll them straight away.
        this.scheduler.wake();
      }
      return {
        version: VERSION,
        machine: app.machine,
        isTideMachine: app.isTideMachine(),
        data: app.paths.data,
      };
    });
    rpc.handle("line", () => lineView(app.store));
    rpc.handle("status", () => statusView(app, VERSION));
    // Read-only: what an item came from, for the app's look into it while scouring the tides.
    rpc.handle("item.context", (params) => {
      const { id, limit } = (params ?? {}) as { id?: unknown; limit?: unknown };
      const ctx = typeof id === "string"
        ? itemContext(app.store, id, typeof limit === "number" ? Math.min(limit, 50) : 8)
        : null;
      if (!ctx) throw new Error(`no item ${id}`);
      return ctx;
    });
    rpc.handle("act", (params) => {
      const { id, kind } = (params ?? {}) as { id?: string; kind?: ActionKind };
      if (!kind || !ACTIONS.includes(kind)) throw new Error(`unknown action ${kind}`);
      const item = typeof id === "string" ? app.store.getItem(id) : null;
      if (!item) throw new Error(`no item ${id}`);
      const status = app.store.recordAction(item.id, kind, app.machine);
      this.changed();
      const tell = kind === "done"
        ? app.store.itemPeople(item.id).filter((p) => p.role === "should_tell").map((p) => ({
          name: clean(p.displayName),
          note: p.note ? clean(p.note) : null,
        }))
        : [];
      return { status, tell };
    });
    rpc.handle("submit", (params) => {
      const text = (params as { text?: unknown } | null)?.text;
      if (typeof text !== "string" || !clean(text)) throw new Error("nothing to add");
      // Until the input box learns to link (milestone 4), what you type becomes a kept item.
      const now = new Date();
      const id = app.store.tx(() => {
        const id = app.store.createItem({
          title: truncate(clean(text), 140),
          importance: 0.5,
          lastEvidenceAt: now.toISOString(),
        }, now);
        app.store.recordAction(id, "keep", app.machine, now);
        return id;
      });
      this.changed();
      return lineEntry(app.store, app.store.getItem(id)!, null);
    });
    // Write-only: no method ever sends a secret back, to the app or anyone else on the socket.
    rpc.handle("secrets.set", async (params) => {
      const { current, key, value } = (params ?? {}) as Record<string, unknown>;
      if (typeof current !== "string" || typeof key !== "string" || typeof value !== "string") {
        throw new Error("secrets.set needs current, key and value");
      }
      const cur = await this.#current(current);
      const { changed } = await app.setSecret(cur, key, value);
      app.log.info(`${cur.id}: ${key} ${changed ? "updated" : "unchanged"} from the app`);
      this.changed();
      // Answer with a real poll, so the app can say whether the token works and whose it is.
      return await this.#check(cur, { fresh: changed });
    });
    // Polls one current now, e.g. after the user chose Signal chats in Settings.
    rpc.handle("currents.poll", async (params) => {
      const { current } = (params ?? {}) as Record<string, unknown>;
      if (typeof current !== "string") throw new Error("currents.poll needs a current");
      return await this.#check(await this.#current(current));
    });
    // The folders the git current reads pushes from, with how many repositories each holds.
    rpc.handle("git.folders", async () => await gitFolderView(app));
    // Replaces them (from the app's Settings), then polls the git current so it starts at once.
    rpc.handle("git.setFolders", async (params) => {
      const { folders } = (params ?? {}) as { folders?: unknown };
      if (!Array.isArray(folders) || !folders.every((f) => typeof f === "string")) {
        throw new Error("git.setFolders needs folders");
      }
      await setGitFolders(app.paths, folders);
      const view = await gitFolderView(app, { fresh: true });
      const cur = (await app.currents()).find((c) => c.id === "git");
      if (cur) await this.#check(cur);
      return view;
    });
    rpc.handle("tideNow", () => {
      this.scheduler.wake({ poll: true, tide: true });
      return null;
    });
    rpc.handle("ping", () => "pong");
  }

  async #current(id: string): Promise<InstalledCurrent> {
    const cur = (await this.app.currents()).find((c) => c.id === id);
    if (!cur) throw new Error(`no current ${id}`);
    return cur;
  }

  /** Polls a current now and says how it went, for the app's Settings. */
  async #check(
    cur: InstalledCurrent,
    opts: { fresh?: boolean } = {},
  ): Promise<{ ok: boolean; account: string | null; error: string | null }> {
    try {
      const missing = await this.app.host.missingCapabilities(cur);
      if (missing.length > 0) throw new Error(`${cur.manifest.name} needs ${missing.join(", ")}`);
      const report = await this.app.poll(cur, opts);
      if (report.inserted > 0) this.scheduler.wake();
      return { ok: true, account: report.account, error: null };
    } catch (e) {
      return { ok: false, account: null, error: clean(errorMessage(e)) };
    } finally {
      this.changed();
    }
  }
}

export async function gitFolderView(
  app: Tideline,
  opts: { fresh?: boolean } = {},
): Promise<{ folders: { path: string; repos: number }[] }> {
  const folders = [];
  for (const path of await gitFolders(app.paths)) {
    folders.push({ path, repos: (await findRepos([path], opts)).length });
  }
  return { folders };
}

async function isLive(path: string): Promise<boolean> {
  try {
    const conn = await Deno.connect({ transport: "unix", path });
    conn.close();
    return true;
  } catch {
    return false;
  }
}
