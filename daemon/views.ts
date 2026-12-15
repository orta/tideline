// JSON shapes the daemon serves over its socket. The Swift app decodes these (app/Sources/Tideline/
// Models.swift); change both together.

import type { Tideline } from "./app.ts";
import { theLine } from "./fade.ts";
import type { Item, Store, StoredObservation } from "./store/store.ts";
import { redactCode } from "../sdk/text.ts";
import { clean, truncate } from "./util.ts";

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
  /** Labels on the issues and PRs behind it, for search. Empty when there are none. */
  labels: string[];
  /** Kept items a tide thinks are done (e.g. the user pushed the fix), until the user answers:
   * Done, or Keep for "not yet". */
  doneSuggestion: { reason: string; at: string; url: string | null } | null;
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

/** A message inside a piece of evidence: what someone said, where the current kept it. */
export interface EvidenceMessage {
  from: string;
  at: string | null;
  text: string;
}

/** One observation behind an item, as the app shows it when you look into the item. */
export interface EvidenceEntry {
  id: string;
  current: string;
  kind: string;
  summary: string;
  occurredAt: string;
  url: string | null;
  /** The conversation, chat, thread, email or repository it happened in, when the current says. */
  place: string | null;
  /** The last few messages, oldest first; a thread's first message leads. Empty when the current
   * keeps none, and then the summary is all there is. */
  messages: EvidenceMessage[];
  /** New messages in the observation that `messages` leaves out. */
  more: number;
  /** When a tide linked it to the item. */
  addedAt: string;
}

/** Something that happened to an item besides evidence arriving. */
export interface ItemEvent {
  /** not_done: the user answered a done suggestion with "not yet". */
  kind: "merged" | "keep" | "dismiss" | "done" | "reopen" | "done_suggested" | "not_done";
  at: string;
  /** For merged: the item folded in. For done_suggested: why the tide thought so. */
  title: string | null;
}

/** Where an item came from: the tide that surfaced it, its evidence, and what happened since. */
export interface ItemContext {
  id: string;
  notes: string | null;
  createdAt: string;
  /** The tide that surfaced it; null when the user added it. */
  origin: { at: string; observationCount: number; backend: string; model: string | null } | null;
  /** Oldest first, at most the limit asked for: the first piece, then the newest. */
  evidence: EvidenceEntry[];
  /** How much evidence there is in all. */
  evidenceCount: number;
  /** Merges and the user's decisions, oldest first. */
  events: ItemEvent[];
}

function httpsUrl(payload: unknown): string | null {
  const url = (payload as { url?: unknown } | null)?.url;
  return typeof url === "string" && url.startsWith("https://") ? url : null;
}

/** The newest evidence link for an item, for opening it in a browser. */
export function itemUrl(store: Store, itemId: string): string | null {
  return newestUrl(store.observationsForItem(itemId));
}

/** `evidence` newest first, as observationsForItem gives it. */
function newestUrl(evidence: StoredObservation[]): string | null {
  for (const o of evidence) {
    const url = httpsUrl(o.payload);
    if (url) return url;
  }
  return null;
}

const MAX_ITEM_LABELS = 20;

/**
 * The labels a current put in its payloads (GitHub's issue and PR labels). Per thread only the
 * newest observation that lists labels counts, so one taken off since doesn't linger; a merged
 * item has the labels of every thread in it. `evidence` newest first.
 */
function itemLabels(evidence: StoredObservation[]): string[] {
  const threads = new Set<string>();
  const labels = new Map<string, string>();
  for (const o of evidence) {
    if (threads.has(o.sourceRef)) continue;
    const list = (o.payload as { labels?: unknown } | null)?.labels;
    if (!Array.isArray(list)) continue;
    threads.add(o.sourceRef);
    for (const l of list) {
      if (typeof l !== "string") continue;
      const label = truncate(clean(l), 50);
      if (label && !labels.has(label.toLowerCase())) labels.set(label.toLowerCase(), label);
    }
  }
  return [...labels.values()].slice(0, MAX_ITEM_LABELS);
}

export function itemContext(store: Store, itemId: string, limit = 8): ItemContext | null {
  const item = store.getItem(itemId);
  if (!item) return null;
  const all = store.itemEvidence(itemId);
  const n = Math.max(0, limit);
  // Where it started, then the newest.
  const shown = all.length <= n ? all : n === 0 ? [] : [all[0], ...all.slice(all.length - (n - 1))];
  const events: ItemEvent[] = [
    ...store.mergedInto(itemId).map((m) => ({
      kind: "merged" as const,
      at: m.at,
      title: truncate(clean(m.title), 140),
    })),
    ...store.itemActions(itemId).map((a) => ({
      kind: a.notDone ? "not_done" as const : a.kind,
      at: a.at,
      title: null,
    })),
    ...(item.doneSuggestion
      ? [{
        kind: "done_suggested" as const,
        at: item.doneSuggestion.at,
        title: truncate(clean(item.doneSuggestion.reason), 200),
      }]
      : []),
  ].sort((a, b) => a.at.localeCompare(b.at));
  return {
    id: item.id,
    notes: item.notes ? clean(item.notes) : null,
    createdAt: item.createdAt,
    origin: store.itemOrigin(itemId),
    evidence: shown.map(({ observation: o, addedAt }) => ({
      id: o.id,
      current: o.currentId,
      kind: o.kind,
      summary: truncate(clean(redactCode(o.summary)), 400),
      occurredAt: o.occurredAt,
      url: httpsUrl(o.payload),
      ...said(o.payload, o.sourceRef),
      addedAt,
    })),
    evidenceCount: all.length,
    events,
  };
}

const MESSAGES_SHOWN = 3;

/** Where an observation happened and what was said, from the payload shapes the first-party
 * currents write (Slack, Discord, Signal, iMessage and email keep messages; GitHub keeps the latest
 * comment). Anything else falls back to the summary. */
function said(
  payload: unknown,
  sourceRef: string,
): { place: string | null; messages: EvidenceMessage[]; more: number } {
  const p = (payload ?? {}) as Record<string, unknown>;
  const str = (v: unknown) => (typeof v === "string" && v.trim() ? clean(v) : null);
  const text = (v: unknown) => (typeof v === "string" ? truncate(clean(redactCode(v)), 280) : "");
  const message = (m: unknown): EvidenceMessage | null => {
    const r = (m ?? {}) as Record<string, unknown>;
    const body = text(r.text ?? r.body);
    if (!body) return null;
    return {
      from: truncate(str(r.from ?? r.author) ?? "Someone", 80),
      at: str(r.at),
      text: body,
    };
  };

  let place: string | null = null;
  const thread = p.thread as Record<string, unknown> | undefined;
  if (str(p.conversation)) {
    place = thread ? `Thread in ${str(p.conversation)}` : str(p.conversation);
  } else if (str(p.chat)) place = str(p.chat);
  else if (str(p.subject)) place = str(p.subject);
  else if (str(p.repo) && str(p.branch)) place = `${str(p.repo)}, ${str(p.branch)}`;
  else if (str(p.repo)) place = `${str(p.repo)}${sourceRef.match(/#\d+$/)?.[0] ?? ""}`;

  const list = Array.isArray(p.messages) ? p.messages : p.latest ? [p.latest] : [];
  const all = list.map(message).filter((m): m is EvidenceMessage => m !== null);
  const shown = all.slice(-MESSAGES_SHOWN);
  const first = thread ? message(thread) : null;
  const root = first && !(shown[0]?.from === first.from && shown[0]?.text === first.text)
    ? first
    : null;
  const fresh = typeof p.newMessages === "number" ? p.newMessages : all.length;
  return {
    place: place ? truncate(place, 120) : null,
    messages: root ? [root, ...shown] : shown,
    more: Math.max(0, fresh - shown.length),
  };
}

export function lineEntry(store: Store, item: Item, visibility: number | null): LineEntry {
  const people = store.itemPeople(item.id).filter((p) => !p.isSelf).map((p) => ({
    name: clean(p.displayName),
    role: p.role,
  }));
  const evidence = store.observationsForItem(item.id);
  return {
    id: item.id,
    alias: item.alias,
    title: clean(item.title),
    status: item.status,
    importance: item.importance,
    visibility,
    lastActivity: item.lastEvidenceAt,
    people,
    url: newestUrl(evidence),
    source: store.itemCurrents(item.id)[0] ?? null,
    labels: itemLabels(evidence),
    doneSuggestion: doneSuggestion(store, item),
  };
}

function doneSuggestion(store: Store, item: Item): LineEntry["doneSuggestion"] {
  const s = store.pendingDoneSuggestion(item);
  if (!s) return null;
  const evidence = s.observationIds.map((id) => store.getObservation(id)).filter((o) => o !== null);
  return {
    reason: truncate(clean(s.reason), 200),
    at: s.at,
    url: newestUrl(evidence.sort((a, b) => b.occurredAt.localeCompare(a.occurredAt))),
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
