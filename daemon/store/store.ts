import { DatabaseSync } from "node:sqlite";
import { monotonicUlid } from "@std/ulid";
import type { Cursor, IdentityRef, Observation } from "@tideline/sdk";
import { MIGRATIONS } from "./migrations.ts";
import { sha256Hex, stableStringify } from "../util.ts";

export type ItemStatus = "floating" | "kept" | "done" | "dismissed" | "washed_out";
export type Role = "requester" | "stakeholder" | "waiting_on" | "should_tell";
export type ActionKind = "keep" | "dismiss" | "done" | "reopen";

export const OPEN_STATUSES: ItemStatus[] = ["floating", "kept"];
export const CLOSED_STATUSES: ItemStatus[] = ["done", "dismissed", "washed_out"];

export interface StoredObservation {
  id: string;
  currentId: string;
  sourceRef: string;
  kind: string;
  occurredAt: string;
  observedAt: string;
  actors: IdentityRef[];
  summary: string;
  payload: unknown;
  origin: string;
}

/** A tide's guess that a kept item is done, waiting for the user to say. */
export interface DoneSuggestion {
  reason: string;
  at: string;
  observationIds: string[];
  tideId: string | null;
}

export interface Item {
  id: string;
  alias: number;
  title: string;
  notes: string | null;
  status: ItemStatus;
  importance: number;
  createdAt: string;
  updatedAt: string;
  lastEvidenceAt: string;
  closedAt: string | null;
  mergedInto: string | null;
  /** The latest, whether or not the user has answered it: see pendingDoneSuggestion. */
  doneSuggestion: DoneSuggestion | null;
}

export interface ItemPerson {
  personId: string;
  displayName: string;
  isSelf: boolean;
  role: Role;
  note: string | null;
  identities: IdentityRef[];
}

export interface Person {
  id: string;
  displayName: string;
  isSelf: boolean;
  identities: IdentityRef[];
  openItems: number;
}

export interface TideRow {
  id: string;
  machine: string;
  startedAt: string;
  finishedAt: string | null;
  status: "running" | "ok" | "error";
  backend: string;
  model: string | null;
  promptVersion: string;
  observationCount: number;
  ops: unknown[] | null;
  rejectedOps: unknown[] | null;
  error: string | null;
  costUsd: number | null;
  inputTokens: number | null;
  outputTokens: number | null;
  durationMs: number | null;
}

type Row = Record<string, unknown>;
type SqlValue = string | number | bigint | null | Uint8Array;

export class Store {
  readonly db: DatabaseSync;
  #txDepth = 0;

  private constructor(db: DatabaseSync) {
    this.db = db;
  }

  static open(path: string): Store {
    const db = new DatabaseSync(path);
    db.exec("PRAGMA foreign_keys = ON");
    db.exec("PRAGMA busy_timeout = 5000");
    if (path !== ":memory:") db.exec("PRAGMA journal_mode = WAL");
    const store = new Store(db);
    store.migrate();
    return store;
  }

  close(): void {
    this.db.close();
  }

  migrate(): void {
    this.db.exec(
      "CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY, applied_at TEXT NOT NULL)",
    );
    const applied = new Set(
      this.all("SELECT version FROM schema_migrations").map((r) => Number(r.version)),
    );
    for (const m of MIGRATIONS) {
      if (applied.has(m.version)) continue;
      this.tx(() => {
        this.db.exec(m.sql);
        this.run(
          "INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)",
          m.version,
          new Date().toISOString(),
        );
      });
    }
  }

  /** Runs fn in one transaction. fn must be synchronous; nested calls join the outer one. */
  tx<T>(fn: () => T): T {
    if (this.#txDepth > 0) {
      this.#txDepth++;
      try {
        return fn();
      } finally {
        this.#txDepth--;
      }
    }
    this.db.exec("BEGIN IMMEDIATE");
    this.#txDepth = 1;
    try {
      const result = fn();
      this.db.exec("COMMIT");
      return result;
    } catch (e) {
      this.db.exec("ROLLBACK");
      throw e;
    } finally {
      this.#txDepth = 0;
    }
  }

  // ---- small query helpers -------------------------------------------------------------

  private run(sql: string, ...params: SqlValue[]) {
    return this.db.prepare(sql).run(...params);
  }

  /**
   * One row. Deliberately not StatementSync.get(): in Deno 2.2's node:sqlite it leaves the
   * statement un-reset, which holds a read snapshot open, so a long-lived connection (the daemon)
   * stops seeing other processes' writes and WAL checkpoints stall. all() runs to completion.
   * Callers' queries return at most one row.
   */
  private get(sql: string, ...params: SqlValue[]): Row | undefined {
    return (this.db.prepare(sql).all(...params) as Row[])[0];
  }

  private all(sql: string, ...params: SqlValue[]): Row[] {
    return this.db.prepare(sql).all(...params) as Row[];
  }

  // ---- settings ------------------------------------------------------------------------

  getSetting(key: string): string | null {
    return (this.get("SELECT value FROM settings WHERE key = ?", key)?.value as string) ?? null;
  }

  setSetting(key: string, value: string): void {
    this.run(
      "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
      key,
      value,
    );
  }

  // ---- observations --------------------------------------------------------------------

  /** Inserts observations, skipping any already stored with the same (sourceRef, content hash). */
  async insertObservations(
    currentId: string,
    observations: Observation[],
    origin: string,
    now = new Date(),
  ): Promise<{ inserted: number }> {
    const hashed = await Promise.all(observations.map(async (o) => ({
      o,
      hash: await sha256Hex(stableStringify({
        kind: o.kind,
        occurredAt: o.occurredAt,
        actors: o.actors,
        summary: o.summary,
        payload: o.payload ?? null,
      })),
    })));
    const observedAt = now.toISOString();
    return this.tx(() => {
      const stmt = this.db.prepare(`
        INSERT OR IGNORE INTO observations
          (id, current_id, source_ref, content_hash, kind, occurred_at, observed_at, actors, summary, payload, origin)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`);
      let inserted = 0;
      for (const { o, hash } of hashed) {
        const r = stmt.run(
          monotonicUlid(),
          currentId,
          o.sourceRef,
          hash,
          o.kind,
          new Date(o.occurredAt).toISOString(),
          observedAt,
          JSON.stringify(o.actors),
          o.summary,
          JSON.stringify(o.payload ?? null),
          origin,
        );
        inserted += Number(r.changes);
      }
      return { inserted };
    });
  }

  /**
   * Observations no successful tide has consumed yet, oldest first. Those from low-priority
   * currents come after every other current's, so they only fill the room that's left.
   */
  untidedObservations(limit: number, lowPriority: string[] = []): StoredObservation[] {
    const low = lowPriority.length
      ? `o.current_id IN (${lowPriority.map(() => "?").join(", ")}), `
      : "";
    return this.all(
      `SELECT * FROM observations o
       WHERE NOT EXISTS (SELECT 1 FROM tide_inputs t WHERE t.observation_id = o.id)
       ORDER BY ${low}o.occurred_at, o.id LIMIT ?`,
      ...lowPriority,
      limit,
    ).map(toObservation);
  }

  untidedSummary(): { currentId: string; kind: string; count: number }[] {
    return this.all(
      `SELECT current_id, kind, COUNT(*) AS count FROM observations o
       WHERE NOT EXISTS (SELECT 1 FROM tide_inputs t WHERE t.observation_id = o.id)
       GROUP BY current_id, kind`,
    ).map((r) => ({
      currentId: r.current_id as string,
      kind: r.kind as string,
      count: Number(r.count),
    }));
  }

  getObservation(id: string): StoredObservation | null {
    const r = this.get("SELECT * FROM observations WHERE id = ?", id);
    return r ? toObservation(r) : null;
  }

  recentObservations(limit: number): StoredObservation[] {
    return this.all("SELECT * FROM observations ORDER BY occurred_at DESC, id DESC LIMIT ?", limit)
      .map(toObservation);
  }

  observationsForItem(itemId: string): StoredObservation[] {
    return this.all(
      `SELECT o.* FROM observations o JOIN item_evidence e ON e.observation_id = o.id
       WHERE e.item_id = ? ORDER BY o.occurred_at DESC`,
      itemId,
    ).map(toObservation);
  }

  // ---- cursors (local) -----------------------------------------------------------------

  getCursor(currentId: string): {
    cursor: Cursor;
    polledAt: string | null;
    lastError: string | null;
    account: string | null;
  } | null {
    const r = this.get("SELECT * FROM cursors WHERE current_id = ?", currentId);
    if (!r) return null;
    return {
      cursor: r.cursor ? JSON.parse(r.cursor as string) : null,
      polledAt: r.polled_at as string | null,
      lastError: r.last_error as string | null,
      account: r.account as string | null,
    };
  }

  /** After a successful poll. `account` is who the current polled as; null keeps the last one. */
  saveCursor(currentId: string, cursor: Cursor, polledAt: string, account?: string | null): void {
    this.run(
      `INSERT INTO cursors (current_id, cursor, polled_at, last_error, account) VALUES (?, ?, ?, NULL, ?)
       ON CONFLICT(current_id) DO UPDATE SET cursor = excluded.cursor, polled_at = excluded.polled_at,
         last_error = NULL, account = COALESCE(excluded.account, cursors.account)`,
      currentId,
      JSON.stringify(cursor),
      polledAt,
      account ?? null,
    );
  }

  /** Starts a current over, e.g. after its token changed and it may be a different account. */
  forgetCursor(currentId: string): void {
    this.run("DELETE FROM cursors WHERE current_id = ?", currentId);
  }

  recordPollError(currentId: string, error: string, polledAt: string): void {
    this.run(
      `INSERT INTO cursors (current_id, cursor, polled_at, last_error) VALUES (?, NULL, ?, ?)
       ON CONFLICT(current_id) DO UPDATE SET polled_at = excluded.polled_at, last_error = excluded.last_error`,
      currentId,
      polledAt,
      error,
    );
  }

  // ---- people --------------------------------------------------------------------------

  personIdFor(ref: IdentityRef): string | null {
    return (this.get(
      "SELECT person_id FROM identities WHERE system = ? AND handle = ?",
      ref.system,
      ref.handle,
    )?.person_id as string) ?? null;
  }

  /**
   * Finds the person behind an identity, creating one if needed. They're named after `ref.name`
   * when the current knows it, else the handle; a person still named after their handle is
   * renamed once a name turns up.
   */
  ensurePerson(ref: IdentityRef, now = new Date()): string {
    const existing = this.personIdFor(ref);
    if (existing) {
      if (ref.name) {
        this.run(
          "UPDATE people SET display_name = ? WHERE id = ? AND display_name = ? AND is_self = 0",
          ref.name,
          existing,
          ref.handle,
        );
      }
      return existing;
    }
    return this.tx(() => {
      const id = monotonicUlid();
      this.run(
        "INSERT INTO people (id, display_name, is_self, created_at) VALUES (?, ?, 0, ?)",
        id,
        ref.name ?? ref.handle,
        now.toISOString(),
      );
      this.run(
        "INSERT INTO identities (system, handle, person_id) VALUES (?, ?, ?)",
        ref.system,
        ref.handle,
        id,
      );
      return id;
    });
  }

  /** Records the user's own identities, re-pointing any that were filed under someone else. */
  ensureSelf(refs: IdentityRef[], now = new Date()): string {
    return this.tx(() => {
      let selfId = this.get("SELECT id FROM people WHERE is_self = 1")?.id as string | undefined;
      if (!selfId) {
        selfId = monotonicUlid();
        this.run(
          "INSERT INTO people (id, display_name, is_self, created_at) VALUES (?, 'you', 1, ?)",
          selfId,
          now.toISOString(),
        );
      }
      for (const ref of refs) {
        this.run(
          `INSERT INTO identities (system, handle, person_id) VALUES (?, ?, ?)
           ON CONFLICT(system, handle) DO UPDATE SET person_id = excluded.person_id`,
          ref.system,
          ref.handle,
          selfId,
        );
      }
      return selfId;
    });
  }

  selfIdentities(): IdentityRef[] {
    return this.all(
      "SELECT i.system, i.handle FROM identities i JOIN people p ON p.id = i.person_id WHERE p.is_self = 1",
    ).map((r) => ({ system: r.system as string, handle: r.handle as string }));
  }

  identitiesOf(personId: string): IdentityRef[] {
    return this.all(
      "SELECT system, handle FROM identities WHERE person_id = ? ORDER BY system, handle",
      personId,
    )
      .map((r) => ({ system: r.system as string, handle: r.handle as string }));
  }

  listPeople(): Person[] {
    return this.all(
      `SELECT p.*, (SELECT COUNT(DISTINCT ip.item_id) FROM item_people ip JOIN items i ON i.id = ip.item_id
                    WHERE ip.person_id = p.id AND i.status IN ('floating', 'kept')) AS open_items
       FROM people p ORDER BY p.is_self DESC, open_items DESC, p.display_name`,
    ).map((r) => ({
      id: r.id as string,
      displayName: r.display_name as string,
      isSelf: r.is_self === 1,
      identities: this.identitiesOf(r.id as string),
      openItems: Number(r.open_items),
    }));
  }

  // ---- items ---------------------------------------------------------------------------

  /** The machine-local short number for an item, assigned on first use. */
  alias(itemId: string): number {
    const existing = this.get("SELECT n FROM item_aliases WHERE item_id = ?", itemId);
    if (existing) return Number(existing.n);
    // Look first: AUTOINCREMENT spends a number even on an ignored insert, leaving gaps.
    return Number(
      this.run("INSERT INTO item_aliases (item_id) VALUES (?)", itemId).lastInsertRowid,
    );
  }

  getItem(id: string): Item | null {
    const r = this.get("SELECT * FROM items WHERE id = ?", id);
    return r ? this.toItem(r) : null;
  }

  itemByAlias(n: number): Item | null {
    const r = this.get(
      "SELECT i.* FROM items i JOIN item_aliases a ON a.item_id = i.id WHERE a.n = ?",
      n,
    );
    return r ? this.toItem(r) : null;
  }

  listItems(statuses: ItemStatus[]): Item[] {
    const marks = statuses.map(() => "?").join(", ");
    return this.all(
      `SELECT * FROM items WHERE status IN (${marks}) ORDER BY last_evidence_at DESC`,
      ...statuses,
    ).map((r) => this.toItem(r));
  }

  /** What a tide gets to see: open items plus items closed since `closedSince`. */
  itemsForTide(closedSince: string): Item[] {
    return this.all(
      `SELECT * FROM items
       WHERE status IN ('floating', 'kept') OR (closed_at IS NOT NULL AND closed_at >= ? AND merged_into IS NULL)
       ORDER BY last_evidence_at DESC`,
      closedSince,
    ).map((r) => this.toItem(r));
  }

  itemPeople(itemId: string): ItemPerson[] {
    return this.all(
      `SELECT ip.*, p.display_name, p.is_self FROM item_people ip JOIN people p ON p.id = ip.person_id
       WHERE ip.item_id = ? ORDER BY ip.role, p.display_name`,
      itemId,
    ).map((r) => ({
      personId: r.person_id as string,
      displayName: r.display_name as string,
      isSelf: r.is_self === 1,
      role: r.role as Role,
      note: r.note as string | null,
      identities: this.identitiesOf(r.person_id as string),
    }));
  }

  itemSourceRefs(itemId: string): string[] {
    return this.all(
      `SELECT DISTINCT o.source_ref FROM observations o JOIN item_evidence e ON e.observation_id = o.id
       WHERE e.item_id = ? ORDER BY o.source_ref`,
      itemId,
    ).map((r) => r.source_ref as string);
  }

  itemCurrents(itemId: string): string[] {
    return this.all(
      `SELECT DISTINCT o.current_id FROM observations o JOIN item_evidence e ON e.observation_id = o.id
       WHERE e.item_id = ?`,
      itemId,
    ).map((r) => r.current_id as string);
  }

  /** An item's evidence, oldest first, with when each piece was linked to it. */
  itemEvidence(itemId: string): { observation: StoredObservation; addedAt: string }[] {
    return this.all(
      `SELECT o.*, e.added_at AS linked_at FROM observations o
       JOIN item_evidence e ON e.observation_id = o.id
       WHERE e.item_id = ? ORDER BY o.occurred_at ASC, o.id ASC`,
      itemId,
    ).map((r) => ({ observation: toObservation(r), addedAt: r.linked_at as string }));
  }

  /** The tide that first surfaced an item; null for items the user added. */
  itemOrigin(
    itemId: string,
  ): { at: string; observationCount: number; backend: string; model: string | null } | null {
    const r = this.get(
      `SELECT t.started_at, t.observation_count, t.backend, t.model FROM items i
       JOIN tides t ON t.id = i.created_by_tide WHERE i.id = ?`,
      itemId,
    );
    return r
      ? {
        at: r.started_at as string,
        observationCount: Number(r.observation_count),
        backend: r.backend as string,
        model: r.model as string | null,
      }
      : null;
  }

  /** Items a tide folded into this one, oldest first. */
  mergedInto(itemId: string): { title: string; at: string }[] {
    return this.all(
      `SELECT title, COALESCE(closed_at, updated_at) AS at FROM items
       WHERE merged_into = ? ORDER BY at ASC`,
      itemId,
    ).map((r) => ({ title: r.title as string, at: r.at as string }));
  }

  /** The user's decisions on an item, oldest first. `notDone`: a keep that answered "done?". */
  itemActions(itemId: string): { kind: ActionKind; at: string; notDone: boolean }[] {
    return this.all(
      "SELECT kind, at, payload FROM actions WHERE item_id = ? ORDER BY at ASC, id ASC",
      itemId,
    )
      .map((r) => ({
        kind: r.kind as ActionKind,
        at: r.at as string,
        notDone: (r.payload as string).includes('"declined":"done"'),
      }));
  }

  /**
   * The item's done suggestion while it still needs an answer: the item is kept and the user
   * hasn't acted on it since. Done, dismiss and "not yet" (a keep) all answer it.
   */
  pendingDoneSuggestion(item: Item): DoneSuggestion | null {
    const s = item.doneSuggestion;
    if (!s || item.status !== "kept") return null;
    const last = this.get("SELECT MAX(at) AS at FROM actions WHERE item_id = ?", item.id)
      ?.at as string | null;
    return last && last >= s.at ? null : s;
  }

  suggestDone(
    itemId: string,
    s: { reason: string; observationIds: string[]; tideId: string | null },
    now = new Date(),
  ): void {
    const at = now.toISOString();
    this.run(
      "UPDATE items SET done_suggestion = ?, updated_at = ? WHERE id = ?",
      JSON.stringify({ ...s, at }),
      at,
      itemId,
    );
  }

  evidenceCount(itemId: string): number {
    return Number(
      this.get("SELECT COUNT(*) AS n FROM item_evidence WHERE item_id = ?", itemId)!.n,
    );
  }

  createItem(
    fields: {
      title: string;
      notes?: string | null;
      importance: number;
      lastEvidenceAt: string;
      tideId?: string;
    },
    now = new Date(),
  ): string {
    const id = monotonicUlid();
    const at = now.toISOString();
    this.run(
      `INSERT INTO items (id, title, notes, status, importance, created_at, updated_at, last_evidence_at, created_by_tide)
       VALUES (?, ?, ?, 'floating', ?, ?, ?, ?, ?)`,
      id,
      fields.title,
      fields.notes ?? null,
      fields.importance,
      at,
      at,
      fields.lastEvidenceAt,
      fields.tideId ?? null,
    );
    this.alias(id);
    return id;
  }

  addEvidence(itemId: string, observationIds: string[], now = new Date()): void {
    const at = now.toISOString();
    this.tx(() => {
      for (const oid of observationIds) {
        this.run(
          "INSERT OR IGNORE INTO item_evidence (item_id, observation_id, added_at) VALUES (?, ?, ?)",
          itemId,
          oid,
          at,
        );
      }
      // last_evidence_at follows the newest observation, so fading restarts when something new happens.
      this.run(
        `UPDATE items SET updated_at = ?, last_evidence_at = MAX(last_evidence_at, COALESCE(
           (SELECT MAX(o.occurred_at) FROM observations o JOIN item_evidence e ON e.observation_id = o.id
            WHERE e.item_id = items.id), last_evidence_at))
         WHERE id = ?`,
        at,
        itemId,
      );
    });
  }

  linkPerson(itemId: string, personId: string, role: Role, note: string | null = null): void {
    this.run(
      `INSERT INTO item_people (item_id, person_id, role, note) VALUES (?, ?, ?, ?)
       ON CONFLICT(item_id, person_id, role) DO UPDATE SET note = COALESCE(excluded.note, item_people.note)`,
      itemId,
      personId,
      role,
      note,
    );
  }

  setImportance(itemId: string, importance: number, now = new Date()): void {
    this.run(
      "UPDATE items SET importance = ?, updated_at = ? WHERE id = ?",
      importance,
      now.toISOString(),
      itemId,
    );
  }

  setTitle(itemId: string, title: string, now = new Date()): void {
    this.run(
      "UPDATE items SET title = ?, updated_at = ? WHERE id = ?",
      title,
      now.toISOString(),
      itemId,
    );
  }

  setStatus(itemId: string, status: ItemStatus, now = new Date()): void {
    const at = now.toISOString();
    const closedAt = CLOSED_STATUSES.includes(status) ? at : null;
    this.run(
      "UPDATE items SET status = ?, updated_at = ?, closed_at = ? WHERE id = ?",
      status,
      at,
      closedAt,
      itemId,
    );
  }

  /** Moves evidence and people from one item to another and retires the first. */
  mergeItems(fromId: string, intoId: string, now = new Date()): void {
    this.tx(() => {
      const evidence = this.all(
        "SELECT observation_id FROM item_evidence WHERE item_id = ?",
        fromId,
      )
        .map((r) => r.observation_id as string);
      this.addEvidence(intoId, evidence, now);
      this.run(
        `INSERT OR IGNORE INTO item_people (item_id, person_id, role, note)
         SELECT ?, person_id, role, note FROM item_people WHERE item_id = ?`,
        intoId,
        fromId,
      );
      this.run(
        `UPDATE items SET importance = MAX(importance, (SELECT importance FROM items WHERE id = ?)), updated_at = ?
         WHERE id = ?`,
        fromId,
        now.toISOString(),
        intoId,
      );
      this.setStatus(fromId, "washed_out", now);
      this.run("UPDATE items SET merged_into = ? WHERE id = ?", intoId, fromId);
    });
  }

  // ---- actions -------------------------------------------------------------------------

  /**
   * Records the user's decision and applies it to the item in the same transaction. Keeping an
   * item that a tide thinks is done answers "not yet", which the action's payload notes.
   */
  recordAction(itemId: string, kind: ActionKind, origin: string, now = new Date()): ItemStatus {
    const item = this.getItem(itemId);
    const payload = kind === "keep" && item && this.pendingDoneSuggestion(item)
      ? '{"declined":"done"}'
      : "{}";
    const status: ItemStatus = kind === "keep"
      ? "kept"
      : kind === "dismiss"
      ? "dismissed"
      : kind === "done"
      ? "done"
      : "floating";
    this.tx(() => {
      this.run(
        "INSERT INTO actions (id, item_id, kind, payload, at, origin) VALUES (?, ?, ?, ?, ?, ?)",
        monotonicUlid(),
        itemId,
        kind,
        payload,
        now.toISOString(),
        origin,
      );
      this.setStatus(itemId, status, now);
      // Reopening a washed-out item gives it a fresh start, or it would wash out again at once.
      if (kind === "reopen") {
        this.run(
          "UPDATE items SET last_evidence_at = MAX(last_evidence_at, ?), merged_into = NULL WHERE id = ?",
          now.toISOString(),
          itemId,
        );
      }
    });
    return status;
  }

  /** dismiss / (dismiss + keep) per current, damped so a handful of decisions can't swing it. */
  dismissRates(since: string): Map<string, number> {
    const rows = this.all(
      `SELECT o.current_id,
              COUNT(DISTINCT CASE WHEN a.kind = 'dismiss' THEN a.id END) AS dismissed,
              COUNT(DISTINCT CASE WHEN a.kind IN ('keep', 'done') THEN a.id END) AS kept
       FROM actions a
       JOIN item_evidence e ON e.item_id = a.item_id
       JOIN observations o ON o.id = e.observation_id
       WHERE a.at >= ?
       GROUP BY o.current_id`,
      since,
    );
    const rates = new Map<string, number>();
    for (const r of rows) {
      const d = Number(r.dismissed), k = Number(r.kept);
      rates.set(r.current_id as string, d / (d + k + 4));
    }
    return rates;
  }

  // ---- tides ---------------------------------------------------------------------------

  startTide(row: {
    id: string;
    machine: string;
    backend: string;
    promptVersion: string;
    observationCount: number;
  }, now = new Date()): void {
    this.run(
      `INSERT INTO tides (id, machine, started_at, status, backend, prompt_version, observation_count)
       VALUES (?, ?, ?, 'running', ?, ?, ?)`,
      row.id,
      row.machine,
      now.toISOString(),
      row.backend,
      row.promptVersion,
      row.observationCount,
    );
  }

  finishTide(id: string, fields: {
    status: "ok" | "error";
    model?: string | null;
    ops?: unknown[];
    rejectedOps?: unknown[];
    error?: string;
    costUsd?: number | null;
    inputTokens?: number | null;
    outputTokens?: number | null;
    durationMs?: number;
    consumed?: string[];
  }, now = new Date()): void {
    this.tx(() => {
      this.run(
        `UPDATE tides SET status = ?, finished_at = ?, model = ?, ops = ?, rejected_ops = ?, error = ?,
                          cost_usd = ?, input_tokens = ?, output_tokens = ?, duration_ms = ?
         WHERE id = ?`,
        fields.status,
        now.toISOString(),
        fields.model ?? null,
        fields.ops ? JSON.stringify(fields.ops) : null,
        fields.rejectedOps ? JSON.stringify(fields.rejectedOps) : null,
        fields.error ?? null,
        fields.costUsd ?? null,
        fields.inputTokens ?? null,
        fields.outputTokens ?? null,
        fields.durationMs ?? null,
        id,
      );
      for (const oid of fields.consumed ?? []) {
        this.run(
          "INSERT OR IGNORE INTO tide_inputs (tide_id, observation_id) VALUES (?, ?)",
          id,
          oid,
        );
      }
    });
  }

  /** A tide left 'running' by a crash never finished; mark it so it doesn't look in progress. */
  failStaleTides(olderThan: string): number {
    return Number(
      this.run(
        "UPDATE tides SET status = 'error', error = 'abandoned (daemon stopped mid-tide)' WHERE status = 'running' AND started_at < ?",
        olderThan,
      ).changes,
    );
  }

  /** Total tide spend since a moment, in USD. */
  costSince(since: string): number {
    return Number(
      this.get("SELECT COALESCE(SUM(cost_usd), 0) AS c FROM tides WHERE started_at >= ?", since)!.c,
    );
  }

  /** Changes whenever another connection (e.g. the CLI) commits to the database. */
  dataVersion(): number {
    return Number(this.get("PRAGMA data_version")!.data_version);
  }

  lastTide(): TideRow | null {
    const r = this.get("SELECT * FROM tides ORDER BY started_at DESC, id DESC LIMIT 1");
    return r ? toTide(r) : null;
  }

  recentTides(limit: number): TideRow[] {
    return this.all("SELECT * FROM tides ORDER BY started_at DESC, id DESC LIMIT ?", limit)
      .map(toTide);
  }

  private toItem(r: Row): Item {
    return {
      id: r.id as string,
      alias: this.alias(r.id as string),
      title: r.title as string,
      notes: r.notes as string | null,
      status: r.status as ItemStatus,
      importance: Number(r.importance),
      createdAt: r.created_at as string,
      updatedAt: r.updated_at as string,
      lastEvidenceAt: r.last_evidence_at as string,
      closedAt: r.closed_at as string | null,
      mergedInto: r.merged_into as string | null,
      doneSuggestion: parseSuggestion(r.done_suggestion),
    };
  }
}

function parseSuggestion(v: unknown): DoneSuggestion | null {
  if (typeof v !== "string") return null;
  try {
    const s = JSON.parse(v);
    return typeof s?.reason === "string" && typeof s?.at === "string"
      ? {
        reason: s.reason,
        at: s.at,
        observationIds: Array.isArray(s.observationIds) ? s.observationIds : [],
        tideId: typeof s.tideId === "string" ? s.tideId : null,
      }
      : null;
  } catch {
    return null;
  }
}

function toObservation(r: Row): StoredObservation {
  return {
    id: r.id as string,
    currentId: r.current_id as string,
    sourceRef: r.source_ref as string,
    kind: r.kind as string,
    occurredAt: r.occurred_at as string,
    observedAt: r.observed_at as string,
    actors: JSON.parse(r.actors as string),
    summary: r.summary as string,
    payload: JSON.parse(r.payload as string),
    origin: r.origin as string,
  };
}

function toTide(r: Row): TideRow {
  const num = (v: unknown) => (v === null || v === undefined ? null : Number(v));
  return {
    id: r.id as string,
    machine: r.machine as string,
    startedAt: r.started_at as string,
    finishedAt: r.finished_at as string | null,
    status: r.status as TideRow["status"],
    backend: r.backend as string,
    model: r.model as string | null,
    promptVersion: r.prompt_version as string,
    observationCount: Number(r.observation_count),
    ops: r.ops ? JSON.parse(r.ops as string) : null,
    rejectedOps: r.rejected_ops ? JSON.parse(r.rejected_ops as string) : null,
    error: r.error as string | null,
    costUsd: num(r.cost_usd),
    inputTokens: num(r.input_tokens),
    outputTokens: num(r.output_tokens),
    durationMs: num(r.duration_ms),
  };
}
