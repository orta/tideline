import type { IdentityRef } from "@tideline/sdk";
import { describeErrors, validateOp } from "../schemas.ts";
import type { ItemStatus } from "../store/store.ts";
import type { Op, RefMaps } from "./types.ts";

export interface Rejected {
  op: unknown;
  reason: string;
}

/**
 * Checks the model's ops one by one. Schema-valid ops can still be refused: unknown refs, ops on
 * closed items other than attach_evidence, any attempt to wash out, merge away or rename a kept
 * item, and suggest_done on anything but a kept item (the user confirms it; floating items wash
 * out).
 * A rejected op is dropped and logged; the rest of the tide still applies.
 */
export function checkOps(
  output: unknown,
  maps: RefMaps,
  self: IdentityRef[],
): { accepted: Op[]; rejected: Rejected[] } {
  const ops = (output as { ops?: unknown })?.ops;
  if (!Array.isArray(ops)) throw new Error("tide output has no ops array");

  const isSelf = (id: IdentityRef) =>
    self.some((s) => s.system === id.system && s.handle.toLowerCase() === id.handle.toLowerCase());
  const created = new Set<string>();
  const retired = new Set<string>(); // merged away or washed out earlier in this response
  const accepted: Op[] = [];
  const rejected: Rejected[] = [];

  const statusOf = (ref: string): ItemStatus | undefined =>
    created.has(ref) ? "floating" : maps.items.get(ref)?.status;

  for (const raw of ops) {
    const reject = (reason: string) => rejected.push({ op: raw, reason });
    if (!validateOp(raw)) {
      reject(`schema: ${describeErrors(validateOp.errors).slice(0, 300)}`);
      continue;
    }
    const op = raw as Op;

    const evidenceOk = (refs: string[]) => {
      const missing = refs.filter((r) => !maps.observations.has(r));
      if (missing.length) reject(`unknown observation ${missing.join(", ")}`);
      return missing.length === 0;
    };
    const target = (ref: string, allowClosed = false): ItemStatus | null => {
      const status = statusOf(ref);
      if (!status) {
        reject(`unknown item ${ref}`);
        return null;
      }
      if (retired.has(ref)) {
        reject(`${ref} was already merged or washed out in this tide`);
        return null;
      }
      if (!allowClosed && status !== "floating" && status !== "kept") {
        reject(`${ref} is ${status}; only attach_evidence is allowed on closed items`);
        return null;
      }
      return status;
    };

    switch (op.op) {
      case "create": {
        if (created.has(op.key)) {
          reject(`key ${op.key} used twice`);
          break;
        }
        if (!evidenceOk(op.evidence)) break;
        created.add(op.key);
        accepted.push({ ...op, people: (op.people ?? []).filter((p) => !isSelf(p.identity)) });
        break;
      }
      case "attach_evidence":
        if (target(op.item, true) && evidenceOk(op.evidence)) accepted.push(op);
        break;
      case "merge": {
        if (op.from === op.into) {
          reject("cannot merge an item into itself");
          break;
        }
        const from = target(op.from);
        if (!from) break;
        if (from !== "floating") {
          reject(`${op.from} is kept; kept items cannot be merged away`);
          break;
        }
        if (!target(op.into)) break;
        retired.add(op.from);
        accepted.push(op);
        break;
      }
      case "wash_out": {
        const status = target(op.item);
        if (!status) break;
        if (status !== "floating") {
          reject(`${op.item} is kept; kept items cannot be washed out`);
          break;
        }
        retired.add(op.item);
        accepted.push(op);
        break;
      }
      case "link_person":
      case "suggest_tell":
        if (!target(op.item)) break;
        if (isSelf(op.identity)) {
          reject("cannot link the user to their own item");
          break;
        }
        accepted.push(op);
        break;
      case "rescore":
        if (target(op.item)) accepted.push(op);
        break;
      case "retitle": {
        const status = target(op.item);
        if (!status) break;
        if (status !== "floating") {
          reject(`${op.item} is kept; kept items keep their titles`);
          break;
        }
        accepted.push(op);
        break;
      }
      case "suggest_done": {
        const status = target(op.item);
        if (!status) break;
        if (status !== "kept") {
          reject(
            `${op.item} is ${status}; suggest_done is for kept items (wash_out floating ones)`,
          );
          break;
        }
        if (evidenceOk(op.evidence)) accepted.push(op);
        break;
      }
    }
  }
  return { accepted, rejected };
}
