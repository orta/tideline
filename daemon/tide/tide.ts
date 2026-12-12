import { monotonicUlid } from "@std/ulid";
import type { Logger } from "@tideline/sdk";
import { tideOpsSchema } from "../schemas.ts";
import type { Store } from "../store/store.ts";
import { errorMessage } from "../util.ts";
import { applyOps } from "./apply.ts";
import { buildTideInput } from "./input.ts";
import { checkOps, type Rejected } from "./ops.ts";
import { PROMPT_VERSION, renderPrompt, SYSTEM_PROMPT } from "./prompt.ts";
import type { Op, TideBackend } from "./types.ts";

export interface TideDeps {
  store: Store;
  backend: TideBackend;
  machine: string;
  hints: { current: string; notes: string }[];
  maxObservations: number;
  /** Currents whose observations wait until every other current's are in. */
  lowPriority?: string[];
  log?: Logger;
}

export interface TideOutcome {
  tideId: string;
  status: "ok" | "error";
  observations: number;
  accepted: Op[];
  rejected: Rejected[];
  createdItems: string[];
  error?: string;
  costUsd?: number;
  model?: string;
  durationMs: number;
}

/**
 * One tide: take observations no tide has consumed, ask the backend for ops, check them, and
 * apply them in one transaction. On failure nothing is consumed, so the next tide retries.
 * Returns null when there was nothing new.
 */
export async function runTide(
  deps: TideDeps,
  opts: { dryRun?: boolean; now?: Date } = {},
): Promise<TideOutcome | null> {
  const { store, backend } = deps;
  const now = opts.now ?? new Date();
  const observations = store.untidedObservations(deps.maxObservations, deps.lowPriority);
  if (observations.length === 0) return null;

  const { input, maps } = buildTideInput(store, observations, deps.hints, now);
  const tideId = monotonicUlid();
  if (!opts.dryRun) {
    store.startTide({
      id: tideId,
      machine: deps.machine,
      backend: backend.name,
      promptVersion: PROMPT_VERSION,
      observationCount: observations.length,
    }, now);
  }

  const started = performance.now();
  const outcome: TideOutcome = {
    tideId,
    status: "ok",
    observations: observations.length,
    accepted: [],
    rejected: [],
    createdItems: [],
    durationMs: 0,
  };
  try {
    const res = await backend.run({
      system: SYSTEM_PROMPT,
      prompt: renderPrompt(input),
      schema: tideOpsSchema,
      input,
    });
    const { accepted, rejected } = checkOps(res.output, maps, input.you);
    Object.assign(outcome, {
      accepted,
      rejected,
      costUsd: res.costUsd,
      model: res.model,
      durationMs: Math.round(performance.now() - started),
    });
    for (const r of rejected) deps.log?.warn(`tide rejected an op: ${r.reason}`);
    if (opts.dryRun) return outcome;

    store.tx(() => {
      const { created, skipped } = applyOps(store, accepted, maps, tideId, now);
      outcome.createdItems = created;
      outcome.rejected = [...rejected, ...skipped];
      outcome.accepted = accepted.filter((op) => !skipped.some((s) => s.op === op));
      store.finishTide(tideId, {
        status: "ok",
        model: res.model,
        ops: outcome.accepted,
        rejectedOps: outcome.rejected,
        costUsd: res.costUsd,
        inputTokens: res.inputTokens,
        outputTokens: res.outputTokens,
        durationMs: outcome.durationMs,
        consumed: observations.map((o) => o.id),
      });
    });
    return outcome;
  } catch (e) {
    outcome.status = "error";
    outcome.error = errorMessage(e);
    outcome.durationMs = Math.round(performance.now() - started);
    deps.log?.error(`tide failed: ${outcome.error}`);
    if (!opts.dryRun) {
      store.finishTide(tideId, {
        status: "error",
        error: outcome.error,
        durationMs: outcome.durationMs,
      });
    }
    return outcome;
  }
}
