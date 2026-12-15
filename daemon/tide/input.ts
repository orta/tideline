import { redactCode } from "@tideline/sdk";
import type { Store, StoredObservation } from "../store/store.ts";
import { ago, truncate } from "../util.ts";
import type { RefMaps, TideInput, TideItemView } from "./types.ts";

const CLOSED_LOOKBACK_DAYS = 7;
const MAX_ITEMS = 150;
const MAX_STRING = 600;

/**
 * Builds what the model sees, plus the ref maps the applier uses to turn refs back into rows.
 * Everything from a current passes through redactCode here, the one way into a tide: code blocks
 * never reach the model, whichever current they came from.
 */
export function buildTideInput(
  store: Store,
  observations: StoredObservation[],
  hints: { current: string; notes: string }[],
  now = new Date(),
): { input: TideInput; maps: RefMaps } {
  const closedSince = new Date(now.getTime() - CLOSED_LOOKBACK_DAYS * 86_400_000).toISOString();
  const incomingRefs = new Set(observations.map((o) => o.sourceRef));

  // Items about the same things as the new observations always go in; the rest by recency.
  const candidates = store.itemsForTide(closedSince).map((item) => ({
    item,
    sourceRefs: store.itemSourceRefs(item.id),
  }));
  const related = candidates.filter((c) => c.sourceRefs.some((r) => incomingRefs.has(r)));
  const others = candidates.filter((c) => !related.includes(c));
  const chosen = [...related, ...others].slice(0, Math.max(MAX_ITEMS, related.length));

  const maps: RefMaps = { items: new Map(), observations: new Map() };
  const items: TideItemView[] = chosen.map(({ item, sourceRefs }, i) => {
    const ref = `i${i + 1}`;
    maps.items.set(ref, { id: item.id, status: item.status });
    return {
      ref,
      status: item.status,
      title: item.title,
      importance: Math.round(item.importance * 100) / 100,
      lastActivity: `${ago(item.lastEvidenceAt, now)} ago`,
      sourceRefs,
      people: store.itemPeople(item.id).filter((p) => !p.isSelf).map((p) => ({
        name: p.displayName,
        role: p.role,
        identities: p.identities,
      })),
      recentEvidence: store.observationsForItem(item.id).slice(0, 3).map((o) =>
        truncate(redactCode(o.summary), 200)
      ),
      ...(store.pendingDoneSuggestion(item)
        ? { doneSuggested: store.pendingDoneSuggestion(item)!.reason }
        : {}),
    };
  });

  const obsViews = observations.map((o, i) => {
    const ref = `o${i + 1}`;
    maps.observations.set(ref, o);
    return {
      ref,
      current: o.currentId,
      kind: o.kind,
      occurredAt: o.occurredAt,
      sourceRef: o.sourceRef,
      actors: o.actors,
      summary: redactCode(o.summary),
      payload: shrink(o.payload),
    };
  });

  return {
    input: {
      now: now.toISOString(),
      you: store.selfIdentities(),
      hints: hints.map((h) => ({ ...h, notes: redactCode(h.notes) })),
      items,
      observations: obsViews,
    },
    maps,
  };
}

/**
 * Takes code out of every string in a payload, then truncates long ones so one huge comment can't
 * flood the prompt. Redacting first means a cut can't leave half a code block behind.
 */
function shrink(value: unknown, depth = 0): unknown {
  if (typeof value === "string") return truncate(redactCode(value), MAX_STRING);
  if (depth > 6) return "…";
  if (Array.isArray(value)) return value.slice(0, 20).map((v) => shrink(v, depth + 1));
  if (value && typeof value === "object") {
    return Object.fromEntries(
      Object.entries(value).map(([k, v]) => [k, shrink(v, depth + 1)]),
    );
  }
  return value;
}
