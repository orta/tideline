import type { IdentityRef } from "@tideline/sdk";
import type { ItemStatus, Role, StoredObservation } from "../store/store.ts";

// Hand-written to match schemas/tide-ops.json until codegen exists.
export type Op =
  | {
    op: "create";
    key: string;
    title: string;
    notes?: string;
    importance: number;
    evidence: string[];
    people?: { identity: IdentityRef; role: Role }[];
  }
  | { op: "attach_evidence"; item: string; evidence: string[] }
  | { op: "merge"; from: string; into: string; reason?: string }
  | { op: "link_person"; item: string; identity: IdentityRef; role: Role }
  | { op: "rescore"; item: string; importance: number; reason?: string }
  | { op: "retitle"; item: string; title: string; reason?: string }
  | { op: "wash_out"; item: string; reason: string }
  | { op: "suggest_tell"; item: string; identity: IdentityRef; message: string }
  | { op: "suggest_done"; item: string; evidence: string[]; reason: string };

/** What the model sees. Refs are short (i3, o7) so it can't mangle ULIDs. */
export interface TideInput {
  now: string;
  you: IdentityRef[];
  hints: { current: string; notes: string }[];
  items: TideItemView[];
  observations: TideObservationView[];
}

export interface TideItemView {
  ref: string;
  status: ItemStatus;
  title: string;
  importance: number;
  lastActivity: string;
  sourceRefs: string[];
  people: { name: string; role: Role; identities: IdentityRef[] }[];
  recentEvidence: string[];
  /** Kept items already waiting for the user to confirm they're done: why the tide thought so. */
  doneSuggested?: string;
}

export interface TideObservationView {
  ref: string;
  current: string;
  kind: string;
  occurredAt: string;
  sourceRef: string;
  actors: IdentityRef[];
  summary: string;
  payload: unknown;
}

/** Maps the prompt's short refs back to rows. Never sent to the model. */
export interface RefMaps {
  items: Map<string, { id: string; status: ItemStatus }>;
  observations: Map<string, StoredObservation>;
}

export interface TideRequest {
  system: string;
  prompt: string;
  schema: object;
  input: TideInput;
}

export interface TideResponse {
  output: unknown;
  model?: string;
  costUsd?: number;
  inputTokens?: number;
  outputTokens?: number;
}

export interface TideBackend {
  readonly name: string;
  run(req: TideRequest): Promise<TideResponse>;
}
