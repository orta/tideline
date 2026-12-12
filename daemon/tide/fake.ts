import type { Op, TideBackend, TideInput, TideRequest, TideResponse } from "./types.ts";

const URGENT = new Set(["review_requested", "mention", "team_mention", "assign"]);

/**
 * A deterministic backend for tests and for running without an LLM. With no script it groups
 * observations by sourceRef: new things become items, repeats attach to the existing item.
 */
export class FakeBackend implements TideBackend {
  readonly name = "fake";
  readonly requests: TideRequest[] = [];

  constructor(private script?: (input: TideInput) => unknown) {}

  run(req: TideRequest): Promise<TideResponse> {
    this.requests.push(req);
    const output = this.script ? this.script(req.input) : { ops: groupBySource(req.input) };
    return Promise.resolve({ output, model: "fake", costUsd: 0 });
  }
}

export function groupBySource(input: TideInput): Op[] {
  const itemFor = new Map<string, string>();
  for (const item of input.items) {
    for (const ref of item.sourceRefs) if (!itemFor.has(ref)) itemFor.set(ref, item.ref);
  }
  const isYou = (system: string, handle: string) =>
    input.you.some((y) => y.system === system && y.handle === handle);

  const ops: Op[] = [];
  let n = 0;
  for (const o of input.observations) {
    const existing = itemFor.get(o.sourceRef);
    if (existing) {
      ops.push({ op: "attach_evidence", item: existing, evidence: [o.ref] });
      continue;
    }
    const key = `n${++n}`;
    itemFor.set(o.sourceRef, key);
    ops.push({
      op: "create",
      key,
      title: o.summary.slice(0, 120),
      importance: URGENT.has(o.kind) ? 0.7 : 0.4,
      evidence: [o.ref],
      people: o.actors.filter((a) => !isYou(a.system, a.handle)).map((identity) => ({
        identity,
        role: "requester" as const,
      })),
    });
  }
  return ops;
}
