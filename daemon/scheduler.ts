import type { Tideline } from "./app.ts";
import { washOut } from "./fade.ts";
import type { TideBackend } from "./tide/types.ts";
import { errorMessage, truncate } from "./util.ts";
import { itemUrl } from "./views.ts";

const TICK_MS = 30_000;
/** Urgent observations start a tide straight away, but no more often than this. */
const MIN_URGENT_GAP_MS = 60_000;
/** After a failed tide, wait this long before trying again, urgent or not. */
const ERROR_BACKOFF_MS = 5 * 60_000;
/** New items at least this important get a notification, when the app is there to show it. */
const NOTIFY_IMPORTANCE = 0.8;

export interface SchedulerHooks {
  /** Something the app shows has changed. */
  changed(): void;
}

/** The daemon loop: poll currents when due, run tides on the tide machine, wash out faded items. */
export class Scheduler {
  #wake: (() => void) | null = null;
  #force = { poll: false, tide: false };

  constructor(
    private app: Tideline,
    private hooks: SchedulerHooks = { changed() {} },
    /** Overrides the configured tide backend (tests). */
    private backend?: TideBackend,
  ) {}

  /** Runs a tick now instead of waiting. With force, polls and tides even if not due. */
  wake(force: { poll?: boolean; tide?: boolean } = {}): void {
    this.#force.poll ||= !!force.poll;
    this.#force.tide ||= !!force.tide;
    this.#wake?.();
  }

  async run(signal: AbortSignal): Promise<void> {
    const { app } = this;
    app.store.failStaleTides(new Date(Date.now() - 3_600_000).toISOString());
    app.log.info(
      `daemon started (machine ${app.machine}${app.isTideMachine() ? ", runs tides" : ""})`,
    );
    while (!signal.aborted) {
      const force = this.#force;
      this.#force = { poll: false, tide: false };
      try {
        await this.tick(new Date(), force);
      } catch (e) {
        app.log.error(`tick failed: ${errorMessage(e)}`);
      }
      if (this.#force.poll || this.#force.tide) continue; // woken mid-tick
      await new Promise<void>((resolve) => {
        const timer = setTimeout(done, TICK_MS);
        const onAbort = () => done();
        signal.addEventListener("abort", onAbort, { once: true });
        this.#wake = done;
        function done() {
          clearTimeout(timer);
          signal.removeEventListener("abort", onAbort);
          resolve();
        }
      });
      this.#wake = null;
    }
    app.log.info("daemon stopped");
  }

  async tick(now = new Date(), force = { poll: false, tide: false }): Promise<void> {
    const { app } = this;
    const currents = await app.currents();
    let changed = false;

    for (const cur of currents) {
      const polledAt = app.store.getCursor(cur.id)?.polledAt;
      const due = force.poll || !polledAt ||
        now.getTime() - Date.parse(polledAt) >= cur.manifest.schedule.everyMinutes * 60_000;
      if (!due) continue;
      // A current whose capabilities this platform (or the absent app) lacks never half-runs.
      if ((await app.host.missingCapabilities(cur)).length > 0) continue;
      // Nor does one waiting for a token: it isn't failing, it's optional until set up, and
      // setting the token polls it straight away.
      if ((await app.missingSecrets(cur)).length > 0) continue;
      try {
        const { inserted, seen } = await app.poll(cur);
        if (inserted > 0) app.log.info(`${cur.id}: ${inserted} new observations (${seen} seen)`);
      } catch (e) {
        app.log.error(`${cur.id} poll failed: ${errorMessage(e)}`);
      }
      changed = true; // the app shows when each current last polled, and any error
    }

    const urgentKinds = new Map(currents.map((c) => [c.id, c.manifest.urgentKinds ?? []]));
    if (app.isTideMachine() && this.#tideDue(now, force.tide, urgentKinds)) {
      const outcome = await app.tide({ backend: this.backend }); // also washes out
      if (outcome?.status === "ok") {
        app.log.info(
          `tide: ${outcome.observations} observations → ${outcome.accepted.length} ops, ` +
            `${outcome.createdItems.length} new items` +
            (outcome.costUsd ? ` ($${outcome.costUsd.toFixed(4)})` : ""),
        );
        await this.#notifyImportant(outcome.createdItems);
      }
      changed = true;
    } else if (app.isTideMachine()) {
      for (const item of washOut(app.store, now)) {
        app.log.info(`washed out #${item.alias} ${item.title}`);
        changed = true;
      }
    }

    if (changed) this.hooks.changed();
  }

  #tideDue(now: Date, forced: boolean, urgentKinds: Map<string, string[]>): boolean {
    const { app } = this;
    const pending = app.store.untidedSummary();
    if (pending.length === 0) return false;
    if (forced) return true;
    const last = app.store.lastTide();
    const sinceLast = last ? now.getTime() - Date.parse(last.startedAt) : Infinity;
    if (last?.status === "error") return sinceLast >= ERROR_BACKOFF_MS;

    const backlog = last?.status === "ok" &&
      last.observationCount >= app.config.tide.maxObservations;
    if (backlog || sinceLast >= app.config.tide.intervalMinutes * 60_000) return true;
    return sinceLast >= MIN_URGENT_GAP_MS &&
      pending.some((p) => urgentKinds.get(p.currentId)?.includes(p.kind));
  }

  async #notifyImportant(itemIds: string[]): Promise<void> {
    const { app } = this;
    if (!(await app.bridge.capabilities()).includes("notify")) return;
    for (const id of itemIds) {
      const item = app.store.getItem(id);
      if (!item || item.importance < NOTIFY_IMPORTANCE) continue;
      const people = app.store.itemPeople(id).filter((p) => !p.isSelf && p.role === "requester")
        .map((p) => p.displayName);
      try {
        await app.bridge.call("notify", {
          title: truncate(item.title, 120),
          body: people.length ? `from ${people.join(", ")}` : "New on the line",
          url: itemUrl(app.store, id),
        });
      } catch (e) {
        app.log.warn(`notify failed: ${errorMessage(e)}`);
      }
    }
  }
}
