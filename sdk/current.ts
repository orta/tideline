// The contract between the daemon and a current (source plugin).
// Currents import these as types only, so nothing here may have runtime behaviour.

import type { NativeBridge } from "./native.ts";

export interface IdentityRef {
  system: string; // "github" | "slack" | "email" | ...
  handle: string; // login, member id, address
  /** How they appear there, when the handle is an opaque id (a Signal ACI, a Slack member id). */
  name?: string;
}

export interface Observation {
  sourceRef: string; // "github:pr/owner/repo#123"
  kind: string; // "review_requested" | "mention" | "meeting_ended" | ...
  occurredAt: string; // ISO 8601
  actors: IdentityRef[];
  summary: string; // short and written by the current
  payload: unknown;
}

/** Opaque, JSON-serialisable state a current keeps between polls. */
export type Cursor = { [key: string]: unknown } | null;

export interface PollResult {
  observations: Observation[];
  cursor: Cursor;
  /** The user's own identities in this system, e.g. their GitHub login. */
  self?: IdentityRef[];
}

export interface CurrentCore {
  poll(ctx: Ctx, cursor: Cursor): Promise<PollResult>;
}

/** Every hook is optional. Core falls back to its own behaviour if a hook throws or times out. */
export interface CurrentExt {
  filter?(o: Observation): boolean;
  enrich?(o: Observation, ctx: Ctx): Promise<Observation>;
  extraPoll?(ctx: Ctx, cursor: Cursor): Promise<Observation[]>;
  hint?: string;
}

export interface Logger {
  debug(msg: string, data?: unknown): void;
  info(msg: string, data?: unknown): void;
  warn(msg: string, data?: unknown): void;
  error(msg: string, data?: unknown): void;
}

export interface Ctx {
  /** Only the capabilities granted in the manifest and present on this platform. */
  native: NativeBridge;
  /** Scoped to this current; only keys listed in the manifest's `secrets`. */
  secrets: { get(key: string): Promise<string> };
  log: Logger;
}
