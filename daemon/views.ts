// JSON shapes the daemon serves over its socket. The Swift app decodes these (app/Sources/Tideline/
// Models.swift); change both together.

import type { Tideline } from "./app.ts";
import { theLine } from "./fade.ts";
import type { Item, Store } from "./store/store.ts";
import { clean } from "./util.ts";

export interface LineEntry {
  id: string;
  alias: number;
  title: string;
  status: string;
  importance: number;
  /** Floating items only. */
  visibility: number | null;
  lastActivity: string;
  people: { name: string; role: string }[];
  url: string | null;
  source: string | null;
}

export interface StatusView {
  version: string;
  machine: string;
  isTideMachine: boolean;
  pending: number;
  spent24h: number;
  lastTide:
    | { startedAt: string; status: string; costUsd: number | null; error: string | null }
    | null;
  currents: CurrentView[];
  tide: {
    /** What the next tide will use: `claude -p`, or the fake backend when Claude isn't found. */
    backend: "claude-cli" | "fake";
    claudePath: string | null;
    model: string;
  };
}

export interface CurrentView {
  id: string;
  name: string;
  description: string | null;
  polledAt: string | null;
  lastError: string | null;
  /** Who it polls as, e.g. a GitHub login. */
  account: string | null;
  /** Human-readable: "secret token", "signal.messages". */
  missing: string[];
  /** The native capabilities its manifest asks for. */
  native: string[];
  /** Those this platform (or the absent app) doesn't offer: until they're there it doesn't run. */
  unavailable: string[];
  /** Whether each secret is set, and how the app should ask for it. Never the value. */
  secrets: {
    key: string;
    set: boolean;
    label: string;
    help: string | null;
    url: string | null;
    importFrom: string | null;
  }[];
}

/** The newest evidence link for an item, for opening it in a browser. */
export function itemUrl(store: Store, itemId: string): string | null {
  for (const o of store.observationsForItem(itemId)) {
    const url = (o.payload as { url?: unknown } | null)?.url;
    if (typeof url === "string" && url.startsWith("https://")) return url;
  }
  return null;
}

export function lineEntry(store: Store, item: Item, visibility: number | null): LineEntry {
  const people = store.itemPeople(item.id).filter((p) => !p.isSelf).map((p) => ({
    name: clean(p.displayName),
    role: p.role,
  }));
  return {
    id: item.id,
    alias: item.alias,
    title: clean(item.title),
    status: item.status,
    importance: item.importance,
    visibility,
    lastActivity: item.lastEvidenceAt,
    people,
    url: itemUrl(store, item.id),
    source: store.itemCurrents(item.id)[0] ?? null,
  };
}

export function lineView(
  store: Store,
  now = new Date(),
): { floating: LineEntry[]; kept: LineEntry[] } {
  return {
    floating: theLine(store, now).map((e) => lineEntry(store, e.item, e.visibility)),
    kept: store.listItems(["kept"]).map((item) => lineEntry(store, item, null)),
  };
}

export async function statusView(app: Tideline, version: string): Promise<StatusView> {
  const { store } = app;
  const last = store.lastTide();
  const currents: CurrentView[] = [];
  for (const cur of await app.currents()) {
    const state = store.getCursor(cur.id);
    const missing: string[] = [];
    const secrets: CurrentView["secrets"] = [];
    for (const key of cur.manifest.secrets) {
      const set = await app.secrets.get(cur.id, key) !== undefined;
      if (!set) missing.push(`secret ${key}`);
      const setup = cur.manifest.setup?.[key];
      secrets.push({
        key,
        set,
        label: setup?.label ?? key,
        help: setup?.help ?? null,
        url: setup?.url ?? null,
        importFrom: setup?.importFrom ?? null,
      });
    }
    const unavailable = await app.host.missingCapabilities(cur);
    missing.push(...unavailable);
    currents.push({
      id: cur.id,
      name: cur.manifest.name,
      description: cur.manifest.description ?? null,
      polledAt: state?.polledAt ?? null,
      lastError: state?.lastError ? clean(state.lastError) : null,
      account: state?.account ? clean(state.account) : null,
      missing,
      native: cur.manifest.native,
      unavailable,
      secrets,
    });
  }
  const claudePath = app.config.tide.backend === "fake" ? null : await app.claudePath();
  return {
    version,
    machine: app.machine,
    isTideMachine: app.isTideMachine(),
    pending: store.untidedSummary().reduce((n, p) => n + p.count, 0),
    spent24h: store.costSince(new Date(Date.now() - 86_400_000).toISOString()),
    lastTide: last
      ? {
        startedAt: last.startedAt,
        status: last.status,
        costUsd: last.costUsd,
        error: last.error ? clean(last.error) : null,
      }
      : null,
    currents,
    tide: {
      backend: claudePath ? "claude-cli" : "fake",
      claudePath,
      model: app.config.tide.model,
    },
  };
}
