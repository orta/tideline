import type { Store } from "../store/store.ts";
import { clean, truncate } from "../util.ts";
import type { Rejected } from "./ops.ts";
import type { Op, RefMaps } from "./types.ts";

/**
 * Applies checked ops. Call inside a transaction: a tide's ops land together or not at all.
 *
 * The model saw the whiteboard as it was when the tide started; the user may have kept or closed
 * items while it was thinking. Ops that would retire an item are re-checked against the item's
 * status now, inside the transaction, and skipped if they no longer apply.
 */
export function applyOps(
  store: Store,
  ops: Op[],
  maps: RefMaps,
  tideId: string,
  now = new Date(),
): { created: string[]; skipped: Rejected[] } {
  const keyToId = new Map<string, string>();
  const created: string[] = [];
  const skipped: Rejected[] = [];
  const statusNow = (id: string) => store.getItem(id)?.status;
  const resolve = (ref: string): string => {
    const id = keyToId.get(ref) ?? maps.items.get(ref)?.id;
    if (!id) throw new Error(`unresolved item ref ${ref}`); // checkOps should have caught this
    return id;
  };
  const observationIds = (refs: string[]) => refs.map((r) => maps.observations.get(r)!.id);
  // The model names people by {system, handle}; the observations may know what they're called.
  const names = new Map<string, string>();
  for (const o of maps.observations.values()) {
    for (const a of o.actors) if (a.name) names.set(`${a.system}\n${a.handle}`, clean(a.name));
  }
  const person = (identity: { system: string; handle: string }) =>
    store.ensurePerson(
      { ...identity, name: names.get(`${identity.system}\n${identity.handle}`) },
      now,
    );

  for (const op of ops) {
    switch (op.op) {
      case "create": {
        const obs = op.evidence.map((r) => maps.observations.get(r)!);
        const lastEvidenceAt = obs.map((o) => o.occurredAt).sort().at(-1)!;
        const id = store.createItem({
          title: truncate(clean(op.title), 140),
          notes: op.notes ? clean(op.notes) : null,
          importance: op.importance,
          lastEvidenceAt,
          tideId,
        }, now);
        keyToId.set(op.key, id);
        created.push(id);
        store.addEvidence(id, obs.map((o) => o.id), now);
        for (const p of op.people ?? []) {
          store.linkPerson(id, person(p.identity), p.role);
        }
        break;
      }
      case "attach_evidence":
        store.addEvidence(resolve(op.item), observationIds(op.evidence), now);
        break;
      case "merge": {
        const [from, into] = [resolve(op.from), resolve(op.into)];
        const [fromStatus, intoStatus] = [statusNow(from), statusNow(into)];
        if (fromStatus !== "floating" || (intoStatus !== "floating" && intoStatus !== "kept")) {
          skipped.push({
            op,
            reason: `skipped: the user changed ${op.from} or ${op.into} meanwhile`,
          });
          break;
        }
        store.mergeItems(from, into, now);
        break;
      }
      case "link_person":
        store.linkPerson(resolve(op.item), person(op.identity), op.role);
        break;
      case "suggest_tell":
        store.linkPerson(
          resolve(op.item),
          person(op.identity),
          "should_tell",
          clean(op.message),
        );
        break;
      case "rescore":
        store.setImportance(resolve(op.item), op.importance, now);
        break;
      case "retitle": {
        const id = resolve(op.item);
        if (statusNow(id) !== "floating") {
          skipped.push({ op, reason: `skipped: the user changed ${op.item} meanwhile` });
          break;
        }
        store.setTitle(id, truncate(clean(op.title), 140), now);
        break;
      }
      case "suggest_done": {
        const id = resolve(op.item);
        if (statusNow(id) !== "kept") {
          skipped.push({ op, reason: `skipped: the user changed ${op.item} meanwhile` });
          break;
        }
        store.suggestDone(id, {
          reason: truncate(clean(op.reason), 200),
          observationIds: observationIds(op.evidence),
          tideId,
        }, now);
        break;
      }
      case "wash_out": {
        const id = resolve(op.item);
        if (statusNow(id) !== "floating") {
          skipped.push({ op, reason: `skipped: the user changed ${op.item} meanwhile` });
          break;
        }
        store.setStatus(id, "washed_out", now);
        break;
      }
    }
  }
  return { created, skipped };
}
